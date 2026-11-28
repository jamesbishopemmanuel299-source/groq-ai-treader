import json
import os
import math
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import httpx
from dotenv import load_dotenv
from fastapi import FastAPI, Header, HTTPException, Query
from fastapi.responses import HTMLResponse
from pydantic import BaseModel, Field

load_dotenv()

ROOT = Path(__file__).resolve().parent.parent
GROQ_API_KEY = os.getenv("GROQ_API_KEY", "")
GROQ_MODEL = os.getenv("GROQ_MODEL", "openai/gpt-oss-120b")
SYMBOLS = [s.strip().upper() for s in os.getenv(
    "SYMBOLS", "BTCUSDT,ETHUSDT,SOLUSDT,BNBUSDT,XRPUSDT,DOGEUSDT"
).split(",") if s.strip()]
TIMEFRAME = os.getenv("TIMEFRAME", "1h")
WEBHOOK_SECRET = os.getenv("WEBHOOK_SECRET", "")
BINANCE_BASE = "https://api.binance.com"
ALLOWED_INTERVALS = {"1m", "3m", "5m", "15m", "30m", "1h", "2h", "4h", "6h", "8h", "12h", "1d"}

app = FastAPI(title="CREOVOX AI Market Intelligence", version="2.1.0")
LATEST_SIGNALS: list[dict[str, Any]] = []


def remember_signal(signal: dict[str, Any], source: str) -> None:
    signal["signal_source"] = source
    LATEST_SIGNALS.insert(0, signal)
    del LATEST_SIGNALS[50:]


class WebhookAlert(BaseModel):
    symbol: str = Field(min_length=3, max_length=40)
    action: str = Field(pattern="^(BUY|SELL|WAIT)$")
    timeframe: str = "1h"
    price: float | None = None
    entry: float | None = None
    stop_loss: float | None = None
    take_profit_1: float | None = None
    take_profit_2: float | None = None
    take_profit_3: float | None = None
    indicators: dict[str, Any] = Field(default_factory=dict)
    source: str = "TradingView"


def ema(values: list[float], period: int) -> float:
    if len(values) < period:
        return values[-1]
    alpha = 2 / (period + 1)
    result = sum(values[:period]) / period
    for value in values[period:]:
        result = value * alpha + result * (1 - alpha)
    return result


def rsi(values: list[float], period: int = 14) -> float:
    changes = [values[i] - values[i - 1] for i in range(1, len(values))]
    if len(changes) < period:
        return 50.0
    gains = sum(max(x, 0) for x in changes[-period:]) / period
    losses = sum(max(-x, 0) for x in changes[-period:]) / period
    if losses == 0:
        return 100.0
    return 100 - (100 / (1 + gains / losses))


async def get_market_data(symbol: str, interval: str) -> dict[str, Any]:
    if interval not in ALLOWED_INTERVALS:
        raise HTTPException(status_code=400, detail="Unsupported candle timeframe.")
    url = f"{BINANCE_BASE}/api/v3/klines"
    params = {"symbol": symbol, "interval": interval, "limit": 100}
    async with httpx.AsyncClient(timeout=15) as client:
        response = await client.get(url, params=params)
        response.raise_for_status()
        rows = response.json()
    if not isinstance(rows, list) or len(rows) < 30:
        raise HTTPException(status_code=502, detail="Insufficient market candles returned.")
    closes = [float(row[4]) for row in rows]
    highs = [float(row[2]) for row in rows]
    lows = [float(row[3]) for row in rows]
    last = closes[-1]
    fast = ema(closes, 9)
    slow = ema(closes, 21)
    current_rsi = rsi(closes)
    true_ranges = [
        max(highs[i] - lows[i], abs(highs[i] - closes[i - 1]), abs(lows[i] - closes[i - 1]))
        for i in range(1, len(rows))
    ]
    atr = sum(true_ranges[-14:]) / max(1, len(true_ranges[-14:]))
    trend = "BULLISH" if fast > slow else "BEARISH" if fast < slow else "NEUTRAL"
    return {
        "symbol": symbol, "timeframe": interval, "price": last,
        "ema9": fast, "ema21": slow, "rsi14": current_rsi, "atr14": atr,
        "trend": trend,
        "change_24h_pct": ((last / closes[-25]) - 1) * 100 if len(closes) >= 25 else 0,
        "updated_at": datetime.now(timezone.utc).isoformat()
    }


def make_signal(action: str, market: dict[str, Any], confidence: float, reasoning: str, risk_note: str = "") -> dict[str, Any]:
    price = float(market["price"])
    atr = float(market["atr14"])
    if action not in {"BUY", "SELL"} or atr <= 0 or not math.isfinite(atr):
        action = "WAIT"
    if action == "BUY":
        stop = price - 1.5 * atr
        targets = [price + 1.5 * atr, price + 3.0 * atr, price + 4.5 * atr]
    elif action == "SELL":
        stop = price + 1.5 * atr
        targets = [price - 1.5 * atr, price - 3.0 * atr, price - 4.5 * atr]
        if targets[-1] <= 0:
            action = "WAIT"
    else:
        stop, targets = None, [None, None, None]
    if action == "WAIT":
        stop, targets = None, [None, None, None]
    return {
        "symbol": market["symbol"], "action": action, "entry": price,
        "stop_loss": stop, "take_profit_1": targets[0],
        "take_profit_2": targets[1], "take_profit_3": targets[2],
        "confidence": round(max(0, min(100, confidence)), 1),
        "reasoning": reasoning, "risk_note": risk_note or "ATR-based illustrative levels; verify spread, fees and support/resistance.",
        "market": market, "model": GROQ_MODEL, "created_at": datetime.now(timezone.utc).isoformat(),
        "analysis_only": True, "risk_reward": "1:1 / 1:2 / 1:3 before fees"
    }


async def ask_groq(market: dict[str, Any]) -> dict[str, Any]:
    if not GROQ_API_KEY:
        raise HTTPException(status_code=503, detail="GROQ_API_KEY is not configured on the Render service.")
    system = (
        "You are CREOVOX AI, a cautious multi-asset technical analyst for instruments supplied by a connected MT5 broker, including forex, metals, indices, energy, shares, CFDs and crypto. Return only JSON with keys "
        "action (BUY, SELL, WAIT), confidence (0-100), reasoning. Use only supplied snapshot data. "
        "BUY is allowed only when EMA9 > EMA21, trend is BULLISH and RSI is 52-68. "
        "SELL is allowed only when EMA9 < EMA21, trend is BEARISH and RSI is 32-48. "
        "Otherwise choose WAIT. Do not assume the instrument is crypto. Do not invent prices, levels, or promise profit."
    )
    body = {
        "model": GROQ_MODEL, "temperature": 0.1, "max_tokens": 350,
        "response_format": {"type": "json_object"},
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": json.dumps(market)}
        ]
    }
    async with httpx.AsyncClient(timeout=45) as client:
        response = await client.post(
            "https://api.groq.com/openai/v1/chat/completions",
            headers={"Authorization": f"Bearer {GROQ_API_KEY}", "Content-Type": "application/json"},
            json=body
        )
        if response.status_code >= 400:
            raise HTTPException(status_code=502, detail=f"Groq API error ({response.status_code}). Check GROQ_API_KEY and GROQ_MODEL on Render.")
        data = response.json()
    try:
        raw = data["choices"][0]["message"]["content"]
        result = json.loads(raw)
        action = str(result.get("action", "WAIT")).upper()
        confidence = float(result.get("confidence", 0))
        if action not in {"BUY", "SELL", "WAIT"} or not math.isfinite(confidence):
            raise ValueError()
    except (KeyError, TypeError, ValueError, json.JSONDecodeError, IndexError):
        return make_signal("WAIT", market, 0, "Groq response could not be validated.", "No trade: invalid AI response.")
    rsi_value = float(market["rsi14"])
    aligned_buy = market["trend"] == "BULLISH" and market["ema9"] > market["ema21"] and 52 <= rsi_value <= 68
    aligned_sell = market["trend"] == "BEARISH" and market["ema9"] < market["ema21"] and 32 <= rsi_value <= 48
    if confidence < 60:
        action = "WAIT"
    elif action == "BUY" and not aligned_buy:
        action = "WAIT"
    elif action == "SELL" and not aligned_sell:
        action = "WAIT"
    reasoning = str(result.get("reasoning", "No explanation returned by Groq."))[:700]
    if action == "WAIT":
        reasoning = "No confirmed setup: " + reasoning
    return make_signal(action, market, confidence, reasoning)


@app.get("/", response_class=HTMLResponse)
async def dashboard():
    return (ROOT / "dashboard" / "index.html").read_text(encoding="utf-8")


@app.get("/health")
async def health():
    return {"status": "ok", "service": "CREOVOX AI", "groq_configured": bool(GROQ_API_KEY), "version": "2.0.0"}


@app.get("/api/config")
async def config():
    return {"symbols": SYMBOLS, "timeframe": TIMEFRAME, "model": GROQ_MODEL, "analysis_only": True, "refresh_seconds": 60}


@app.get("/api/signals/latest")
async def latest_signals():
    return {"signals": LATEST_SIGNALS, "count": len(LATEST_SIGNALS), "analysis_only": True}


@app.get("/api/scan")
async def scan(symbol: str | None = Query(default=None), timeframe: str | None = Query(default=None)):
    selected = [symbol.upper()] if symbol else SYMBOLS
    interval = timeframe or TIMEFRAME
    if interval not in ALLOWED_INTERVALS:
        raise HTTPException(status_code=400, detail="Unsupported candle timeframe.")
    results = []
    for item in selected[:25]:
        try:
            market = await get_market_data(item, interval)
            signal = await ask_groq(market)
            remember_signal(signal, "dashboard_scan")
            results.append(signal)
        except httpx.HTTPError:
            results.append({"symbol": item, "action": "ERROR", "error": "Market data provider unavailable."})
        except HTTPException as exc:
            results.append({"symbol": item, "action": "ERROR", "error": exc.detail})
    return {"signals": results, "count": len(results), "analysis_only": True, "scanned_at": datetime.now(timezone.utc).isoformat()}


class MT5MarketSnapshot(BaseModel):
    symbol: str = Field(min_length=3, max_length=24)
    timeframe: str = "H1"
    price: float = Field(gt=0)
    ema9: float = Field(gt=0)
    ema21: float = Field(gt=0)
    rsi14: float = Field(ge=0, le=100)
    atr14: float = Field(gt=0)
    trend: str
    change_24h_pct: float = 0.0
    updated_at: str | None = None


@app.post("/api/mt5/analyze")
async def mt5_analyze(snapshot: MT5MarketSnapshot):
    """Analyze any symbol supplied by the connected MT5 terminal; order execution stays in the demo EA."""
    market = snapshot.model_dump()
    market["source"] = "MT5 Market Watch"
    signal = await ask_groq(market)
    return {**signal, "analysis_only": True, "execution": "MT5 demo EA only"}


@app.post("/api/webhook")
async def tradingview_webhook(
    alert: WebhookAlert,
    x_webhook_secret: str | None = Header(default=None),
    secret: str | None = Query(default=None)
):
    if not WEBHOOK_SECRET:
        raise HTTPException(status_code=503, detail="Set WEBHOOK_SECRET in Render before enabling TradingView webhooks.")
    supplied_secret = x_webhook_secret or secret
    if supplied_secret != WEBHOOK_SECRET:
        raise HTTPException(status_code=401, detail="Invalid webhook secret.")

    # TradingView sends syminfo.ticker. Strip exchange prefixes and common perpetual suffixes.
    symbol = alert.symbol.split(":")[-1].upper().replace(".P", "").replace("PERP", "")
    tv_intervals = {"1": "1m", "3": "3m", "5": "5m", "15": "15m", "30": "30m", "60": "1h", "120": "2h", "240": "4h", "360": "6h", "480": "8h", "720": "12h", "D": "1d", "1D": "1d"}
    interval = tv_intervals.get(alert.timeframe, alert.timeframe)
    if interval not in ALLOWED_INTERVALS:
        raise HTTPException(status_code=400, detail="Unsupported TradingView timeframe.")

    # Prefer the EMA/RSI/ATR snapshot supplied by Pine Script so symbols from
    # TradingView do not have to match Binance ticker naming exactly.
    indicators = alert.indicators or {}
    try:
        price = float(alert.price)
        ema_fast = float(indicators["ema_fast"])
        ema_slow = float(indicators["ema_slow"])
        rsi_value = float(indicators["rsi"])
        atr_value = float(indicators["atr"])
        values = [price, ema_fast, ema_slow, rsi_value, atr_value]
        if not all(math.isfinite(v) for v in values) or price <= 0 or atr_value <= 0 or not 0 <= rsi_value <= 100:
            raise ValueError("Invalid indicator snapshot")
        trend = "BULLISH" if ema_fast > ema_slow else "BEARISH" if ema_fast < ema_slow else "NEUTRAL"
        market = {
            "symbol": symbol, "timeframe": interval, "price": price,
            "ema9": ema_fast, "ema21": ema_slow, "rsi14": rsi_value,
            "atr14": atr_value, "trend": trend, "change_24h_pct": 0,
            "source": "TradingView Pine snapshot",
            "tradingview_alert": alert.model_dump(),
            "updated_at": datetime.now(timezone.utc).isoformat()
        }
    except (TypeError, ValueError, KeyError):
        # Older Pine alerts may omit ATR or indicator fields; use the market feed as fallback.
        market = await get_market_data(symbol, interval)
        market["tradingview_alert"] = alert.model_dump()

    signal = await ask_groq(market)
    signal["tradingview_trigger"] = alert.action
    remember_signal(signal, "TradingView webhook")
    return {"received": True, "signal": signal, "analysis_only": True}
