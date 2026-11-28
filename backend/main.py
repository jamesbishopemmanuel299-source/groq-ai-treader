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

app = FastAPI(title="CREOVOX AI Market Intelligence", version="1.0.0")


class WebhookAlert(BaseModel):
    symbol: str = Field(min_length=3, max_length=24)
    action: str = Field(pattern="^(BUY|SELL|WAIT)$")
    timeframe: str = "1h"
    price: float | None = None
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
    url = f"{BINANCE_BASE}/api/v3/klines"
    params = {"symbol": symbol, "interval": interval, "limit": 100}
    async with httpx.AsyncClient(timeout=15) as client:
        response = await client.get(url, params=params)
        response.raise_for_status()
        rows = response.json()
    closes = [float(row[4]) for row in rows]
    highs = [float(row[2]) for row in rows]
    lows = [float(row[3]) for row in rows]
    last = closes[-1]
    fast = ema(closes, 9)
    slow = ema(closes, 21)
    current_rsi = rsi(closes)
    true_ranges = []
    for i in range(1, len(rows)):
        true_ranges.append(max(
            highs[i] - lows[i],
            abs(highs[i] - closes[i - 1]),
            abs(lows[i] - closes[i - 1])
        ))
    atr = sum(true_ranges[-14:]) / max(1, len(true_ranges[-14:]))
    trend = "BULLISH" if fast > slow else "BEARISH" if fast < slow else "NEUTRAL"
    return {
        "symbol": symbol,
        "timeframe": interval,
        "price": last,
        "ema9": fast,
        "ema21": slow,
        "rsi14": current_rsi,
        "atr14": atr,
        "trend": trend,
        "change_24h_pct": ((last / closes[-25]) - 1) * 100 if len(closes) >= 25 else 0,
        "updated_at": datetime.now(timezone.utc).isoformat()
    }


async def ask_groq(market: dict[str, Any]) -> dict[str, Any]:
    if not GROQ_API_KEY:
        raise HTTPException(status_code=503, detail="GROQ_API_KEY is not configured on the server.")
    system = (
        "You are CREOVOX AI, a cautious crypto market analyst. Return only valid JSON with keys: "
        "action (BUY, SELL, or WAIT), entry, stop_loss, take_profit_1, take_profit_2, "
        "take_profit_3, confidence (0-100), reasoning, risk_note. "
        "Use the supplied market data only. Do not promise profits. If the setup is unclear, use WAIT. "
        "For BUY, stop_loss must be below entry and targets above entry. For SELL, stop_loss above "
        "entry and targets below entry. Use numeric prices."
    )
    body = {
        "model": GROQ_MODEL,
        "temperature": 0.2,
        "max_tokens": 700,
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
            raise HTTPException(status_code=502, detail=f"Groq API error ({response.status_code}). Check the server key/model settings.")
        data = response.json()
    raw = data["choices"][0]["message"]["content"]
    try:
        signal = json.loads(raw)
    except (TypeError, json.JSONDecodeError):
        raise HTTPException(status_code=502, detail="Groq returned invalid JSON.")
    action = str(signal.get("action", "WAIT")).upper()
    if action not in {"BUY", "SELL", "WAIT"}:
        action = "WAIT"
    signal["action"] = action
    signal["symbol"] = market["symbol"]
    signal["market"] = market
    signal["model"] = GROQ_MODEL
    signal["created_at"] = datetime.now(timezone.utc).isoformat()
    signal["analysis_only"] = True
    try:
        entry = float(signal["entry"])
        stop = float(signal["stop_loss"])
        tps = [float(signal[f"take_profit_{i}"]) for i in (1, 2, 3)]
        confidence = float(signal["confidence"])
        if not all(math.isfinite(x) and x > 0 for x in [entry, stop, *tps]):
            raise ValueError()
        if not 0 <= confidence <= 100:
            raise ValueError()
        if action == "BUY" and not (stop < entry < tps[0] < tps[1] < tps[2]):
            raise ValueError()
        if action == "SELL" and not (stop > entry > tps[0] > tps[1] > tps[2]):
            raise ValueError()
    except (KeyError, TypeError, ValueError):
        signal.update({
            "action": "WAIT", "entry": market["price"], "stop_loss": None,
            "take_profit_1": None, "take_profit_2": None, "take_profit_3": None,
            "confidence": min(50, max(0, float(signal.get("confidence", 0) or 0))),
            "risk_note": "AI levels failed validation; no actionable setup."
        })
    return signal


@app.get("/", response_class=HTMLResponse)
async def dashboard():
    return (ROOT / "dashboard" / "index.html").read_text(encoding="utf-8")


@app.get("/health")
async def health():
    return {"status": "ok", "service": "CREOVOX AI", "groq_configured": bool(GROQ_API_KEY)}


@app.get("/api/config")
async def config():
    return {"symbols": SYMBOLS, "timeframe": TIMEFRAME, "model": GROQ_MODEL, "analysis_only": True}


@app.get("/api/scan")
async def scan(symbol: str | None = Query(default=None)):
    selected = [symbol.upper()] if symbol else SYMBOLS
    results = []
    for item in selected[:25]:
        try:
            market = await get_market_data(item, TIMEFRAME)
            signal = await ask_groq(market)
            results.append(signal)
        except httpx.HTTPError:
            results.append({"symbol": item, "action": "ERROR", "error": "Market data provider unavailable."})
        except HTTPException as exc:
            results.append({"symbol": item, "action": "ERROR", "error": exc.detail})
    return {"signals": results, "count": len(results), "analysis_only": True}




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
    """Analyze a snapshot supplied by the MT5 demo Expert Advisor."""
    if snapshot.symbol.upper() not in {"BTCUSD", "BTCUSD.M", "BTCUSD."}:
        raise HTTPException(status_code=400, detail="This demo EA endpoint is restricted to BTCUSD symbols.")
    market = snapshot.model_dump()
    market["source"] = "BtcDana MT5 terminal"
    signal = await ask_groq(market)
    return {"signal": signal, "analysis_only": True}


@app.post("/api/webhook")
async def tradingview_webhook(
    alert: WebhookAlert,
    x_webhook_secret: str | None = Header(default=None),
    secret: str | None = Query(default=None)
):
    # Header is preferred for server-to-server clients; query parameter supports
    # TradingView alerts, which generally cannot set arbitrary request headers.
    supplied_secret = x_webhook_secret or secret
    if WEBHOOK_SECRET and supplied_secret != WEBHOOK_SECRET:
        raise HTTPException(status_code=401, detail="Invalid webhook secret.")
    try:
        market = await get_market_data(alert.symbol, alert.timeframe)
        market["tradingview_alert"] = alert.model_dump()
        signal = await ask_groq(market)
        return {"received": True, "signal": signal}
    except httpx.HTTPError:
        raise HTTPException(status_code=502, detail="Unable to retrieve market data.")
