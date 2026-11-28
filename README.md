# CREOVOX AI Market Intelligence

Crypto-only market scanner and AI signal dashboard using public Binance spot market candles and Groq's OpenAI-compatible API. The requested model default is `openai/gpt-oss-120b`.

## Features

- Mobile-friendly dashboard for a configurable crypto watchlist.
- EMA 9/21, RSI 14, ATR 14, trend and 24-hour change.
- Groq-generated BUY / SELL / WAIT analysis with entry, stop loss, TP1–TP3, confidence and reasoning.
- TradingView Pine Script alert webhook.
- Render deployment file and health endpoint.
- Analysis-only: no exchange account connection, trade execution, deposits or withdrawals.

## Deploy to Render

1. Push this repository to GitHub.
2. In Render, choose **New + → Blueprint** and select this repository.
3. Render reads `render.yaml`. Set `GROQ_API_KEY` in the service environment. Create a long random `WEBHOOK_SECRET` if using TradingView alerts.
4. Deploy and open the generated Render URL. Check `/health`.

Required environment:
- `GROQ_API_KEY`: Groq API key (server-side only).
- `GROQ_MODEL`: defaults to `openai/gpt-oss-120b`.
- `SYMBOLS`: comma-separated Binance symbols, e.g. `BTCUSDT,ETHUSDT,SOLUSDT`.
- `TIMEFRAME`: Binance interval such as `15m`, `1h`, or `4h`.
- `WEBHOOK_SECRET`: optional shared secret for webhook requests.

Never commit API keys to GitHub or place them in browser code.

## Local run

```bash
python -m venv .venv
source .venv/bin/activate  # Windows: .venv\Scripts\activate
pip install -r requirements.txt
cp .env.example .env
# Edit .env and add your GROQ_API_KEY
uvicorn backend.main:app --reload
```

Open http://127.0.0.1:8000 and http://127.0.0.1:8000/docs.

## TradingView webhook

1. Add `tradingview/creovox_alerts.pine` to TradingView Pine Editor and add it to a chart.
2. Create an alert and select **Any alert() function call**.
3. Set webhook URL to `https://YOUR-RENDER-SERVICE.onrender.com/api/webhook?secret=YOUR_WEBHOOK_SECRET` when `WEBHOOK_SECRET` is configured. Without a secret, use the URL ending in `/api/webhook`.
4. TradingView sends JSON. The query-string secret is supported because TradingView alerts generally do not provide custom request headers. Treat the webhook URL as sensitive and rotate the secret if it is exposed.

The webhook expects `symbol`, `action`, and optional `timeframe`, `price`, `indicators`, and `source`. It re-fetches current candles from Binance and asks Groq to analyze the market. Note: TradingView ticker names must match Binance symbols (for example BTCUSDT).

## API

- `GET /health` — health and Groq configuration status.
- `GET /api/config` — watchlist and model configuration.
- `GET /api/scan` — scan configured pairs.
- `GET /api/scan?symbol=BTCUSDT` — scan one pair.
- `POST /api/webhook` — TradingView alert endpoint.

## Important limitations

- This initial version scans Binance public spot markets only, not every exchange or every listed coin.
- A scan makes one Groq request per symbol and can take time or incur API usage costs.
- Verify the model is enabled for your Groq account; change `GROQ_MODEL` if needed.
- AI outputs are estimates, not guarantees or personalized financial advice. Validate levels independently and use risk controls.
