import os
import httpx
from contextlib import asynccontextmanager
from fastapi import FastAPI
from pydantic import BaseModel
from apscheduler.schedulers.asyncio import AsyncIOScheduler

import database as db
from scorer import evaluate_deal
from providers import fetch_depop, fetch_vinted

# Active watchlists (can also be persisted in SQLite)
WATCHLIST = [
    {"query": "arc'teryx beta lt", "max_price": 300.0, "min_score": 70.0},
    {"query": "carhartt detroit jacket", "max_price": 140.0, "min_score": 65.0},
    {"query": "stussy zip hoodie", "max_price": 90.0, "min_score": 65.0},
]

NTFY_TOPIC = os.getenv("NTFY_TOPIC", "")  # e.g., "my-secret-depop-alerts"

async def send_push_alert(item: dict):
    if not NTFY_TOPIC:
        return
    msg = (
        f"[{item['platform']}] ${item['price']:.0f} ({item['discount_pct']}% below avg)\n"
        f"{item['title']}\nSize: {item.get('size') or 'N/A'}"
    )
    async with httpx.AsyncClient() as client:
        await client.post(
            f"https://ntfy.sh/{NTFY_TOPIC}",
            content=msg.encode("utf-8"),
            headers={
                "Title": f"Deal Score {item['deal_score']}/100",
                "Click": item["url"],
                "Tags": "fire,shopping_bags",
            },
        )

async def poll_marketplaces():
    for watch in WATCHLIST:
        q = watch["query"]
        max_p = watch.get("max_price")
        min_score = watch.get("min_score", 65.0)

        items = await fetch_depop(q, max_p) + await fetch_vinted(q, max_p)
        baseline = await db.get_historical_prices(q)

        for item in items:
            if item["price"] <= 3.0 or await db.is_seen(item["id"]):
                continue

            score, discount_pct = evaluate_deal(item["price"], baseline, item.get("condition", ""))
            await db.record_price(q, item["price"])
            baseline.append(item["price"])

            item["deal_score"] = score
            item["discount_pct"] = discount_pct

            if score >= min_score:
                await db.save_deal(item)
                await send_push_alert(item)

scheduler = AsyncIOScheduler()

@asynccontextmanager
async def lifespan(app: FastAPI):
    await db.init_db()
    scheduler.add_job(poll_marketplaces, "interval", minutes=2, id="poller")
    scheduler.start()
    yield
    scheduler.shutdown()

app = FastAPI(title="Depop & Vinted Deal Finder API", lifespan=lifespan)

class WatchItem(BaseModel):
    query: str
    max_price: float | None = None
    min_score: float = 65.0

@app.get("/deals")
async def list_deals(min_score: float = 60.0, limit: int = 50):
    return {"deals": await db.get_recent_deals(limit=limit, min_score=min_score)}

@app.get("/watchlist")
async def get_watchlist():
    return {"watchlist": WATCHLIST}

@app.post("/watchlist")
async def add_watchlist(item: WatchItem):
    WATCHLIST.append(item.model_dump())
    return {"status": "added", "watchlist": WATCHLIST}

@app.post("/scan-now")
async def trigger_scan():
    await poll_marketplaces()
    return {"status": "scan_complete"}
