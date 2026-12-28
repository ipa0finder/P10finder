import asyncio
import os
import statistics
import time
from contextlib import asynccontextmanager
from datetime import datetime, timezone

import aiosqlite
import httpx
from apscheduler.schedulers.asyncio import AsyncIOScheduler
from fastapi import FastAPI
from pydantic import BaseModel

# ==============================================================================
# CONFIGURATION & ENV VARS
# ==============================================================================
DB_PATH = os.getenv("DB_PATH", "deals.db")
SCRAPER_API_KEY = os.getenv("SCRAPER_API_KEY", "")
APIFY_TOKEN = os.getenv("APIFY_TOKEN", "")
EBAY_CLIENT_ID = os.getenv("EBAY_CLIENT_ID", "")
EBAY_CLIENT_SECRET = os.getenv("EBAY_CLIENT_SECRET", "")

APIFY_GRAILED_ACTOR = os.getenv("APIFY_GRAILED_ACTOR", "")
APIFY_MERCARI_ACTOR = os.getenv("APIFY_MERCARI_ACTOR", "")
APIFY_POSHMARK_ACTOR = os.getenv("APIFY_POSHMARK_ACTOR", "parsebird~poshmark-listings-scraper")

NTFY_TOPIC = os.getenv("NTFY_TOPIC", "")  # e.g. "my-private-deal-alerts"

WATCHLIST = [
    {"query": "arc'teryx beta lt", "max_price": 300.0, "min_score": 70.0},
    {"query": "carhartt detroit jacket", "max_price": 140.0, "min_score": 65.0},
    {"query": "stussy zip hoodie", "max_price": 90.0, "min_score": 65.0},
]

# ==============================================================================
# DATABASE (SQLITE)
# ==============================================================================
async def init_db():
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute("""
            CREATE TABLE IF NOT EXISTS listings (
                id TEXT PRIMARY KEY,
                platform TEXT NOT NULL,
                query TEXT NOT NULL,
                title TEXT NOT NULL,
                price REAL NOT NULL,
                currency TEXT NOT NULL,
                url TEXT NOT NULL,
                image_url TEXT,
                size TEXT,
                condition TEXT,
                deal_score REAL NOT NULL,
                discount_pct REAL NOT NULL,
                created_at TEXT NOT NULL
            )
        """)
        await db.execute("""
            CREATE TABLE IF NOT EXISTS price_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                platform TEXT NOT NULL,
                query TEXT NOT NULL,
                price REAL NOT NULL,
                recorded_at TEXT NOT NULL
            )
        """)
        await db.commit()


async def is_seen(listing_id: str) -> bool:
    async with aiosqlite.connect(DB_PATH) as db:
        cursor = await db.execute("SELECT 1 FROM listings WHERE id = ?", (listing_id,))
        return await cursor.fetchone() is not None


async def get_historical_prices(platform: str, query: str, limit: int = 100) -> list[float]:
    async with aiosqlite.connect(DB_PATH) as db:
        cursor = await db.execute(
            "SELECT price FROM price_history WHERE platform = ? AND query = ? ORDER BY id DESC LIMIT ?",
            (platform, query.lower(), limit),
        )
        rows = await cursor.fetchall()
        return [row[0] for row in rows]


async def record_price(platform: str, query: str, price: float):
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute(
            "INSERT INTO price_history (platform, query, price, recorded_at) VALUES (?, ?, ?, ?)",
            (platform, query.lower(), price, datetime.now(timezone.utc).isoformat()),
        )
        await db.commit()


async def save_deal(item: dict):
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute(
            """
            INSERT OR IGNORE INTO listings 
            (id, platform, query, title, price, currency, url, image_url, size, condition, deal_score, discount_pct, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                item["id"],
                item["platform"],
                item["query"],
                item["title"],
                item["price"],
                item["currency"],
                item["url"],
                item.get("image_url"),
                item.get("size"),
                item.get("condition"),
                item["deal_score"],
                item["discount_pct"],
                datetime.now(timezone.utc).isoformat(),
            ),
        )
        await db.commit()


async def get_recent_deals(limit: int = 50, min_score: float = 0.0, platform: str | None = None) -> list[dict]:
    async with aiosqlite.connect(DB_PATH) as db:
        db.row_factory = aiosqlite.Row
        if platform:
            cursor = await db.execute(
                "SELECT * FROM listings WHERE deal_score >= ? AND LOWER(platform) = LOWER(?) ORDER BY created_at DESC LIMIT ?",
                (min_score, platform, limit),
            )
        else:
            cursor = await db.execute(
                "SELECT * FROM listings WHERE deal_score >= ? ORDER BY created_at DESC LIMIT ?",
                (min_score, limit),
            )
        rows = await cursor.fetchall()
        return [dict(row) for row in rows]


# ==============================================================================
# DEAL SCORER
# ==============================================================================
def evaluate_deal(price: float, baseline_prices: list[float], condition: str = "") -> tuple[float, float]:
    if price <= 3.0:
        return 0.0, 0.0

    if len(baseline_prices) < 5:
        return 50.0, 0.0

    median_price = statistics.median(baseline_prices)
    if median_price <= 0:
        return 0.0, 0.0

    discount_pct = ((median_price - price) / median_price) * 100.0

    if discount_pct <= 5.0:
        return max(0.0, 40.0 + discount_pct), round(discount_pct, 1)

    score = min(85.0, 40.0 + (discount_pct * 0.9))

    cond_lower = (condition or "").lower()
    if any(tag in cond_lower for tag in ["new", "nwt", "bnwt", "very good"]):
        score += 15.0
    elif "good" in cond_lower:
        score += 7.0

    return round(min(100.0, score), 1), round(discount_pct, 1)


# ==============================================================================
# MARKETPLACE ADAPTERS
# ==============================================================================
_ebay_token: str | None = None
_ebay_token_exp: float = 0.0


async def _get_ebay_token() -> str | None:
    global _ebay_token, _ebay_token_exp
    if not EBAY_CLIENT_ID or not EBAY_CLIENT_SECRET:
        return None
    if _ebay_token and time.time() < _ebay_token_exp - 30:
        return _ebay_token

    async with httpx.AsyncClient(timeout=15.0) as client:
        resp = await client.post(
            "https://api.ebay.com/identity/v1/oauth2/token",
            auth=(EBAY_CLIENT_ID, EBAY_CLIENT_SECRET),
            data={
                "grant_type": "client_credentials",
                "scope": "https://api.ebay.com/oauth/api_scope",
            },
        )
        if resp.status_code != 200:
            return None
        payload = resp.json()
        _ebay_token = payload.get("access_token")
        _ebay_token_exp = time.time() + float(payload.get("expires_in", 7200))
        return _ebay_token


async def fetch_ebay(query: str, max_price: float | None = None) -> list[dict]:
    token = await _get_ebay_token()
    if not token:
        return []

    filters = ["buyingOptions:{FIXED_PRICE}"]
    if max_price is not None:
        filters.append(f"price:[..{max_price}],priceCurrency:USD")

    params = {
        "q": query,
        "sort": "newlyListed",
        "limit": "40",
        "filter": ",".join(filters),
    }

    async with httpx.AsyncClient(timeout=20.0) as client:
        resp = await client.get(
            "https://api.ebay.com/buy/browse/v1/item_summary/search",
            headers={"Authorization": f"Bearer {token}"},
            params=params,
        )
        if resp.status_code != 200:
            return []
        data = resp.json()

    results = []
    for raw in data.get("itemSummaries", []):
        price_obj = raw.get("price") or {}
        try:
            price = float(price_obj.get("value", 0))
        except (TypeError, ValueError):
            continue

        item_id = str(raw.get("itemId", ""))
        image = raw.get("image") or {}
        results.append({
            "id": f"ebay_{item_id}",
            "platform": "eBay",
            "query": query,
            "title": (raw.get("title") or query)[:80],
            "price": price,
            "currency": price_obj.get("currency", "USD"),
            "url": raw.get("itemWebUrl", ""),
            "image_url": image.get("imageUrl"),
            "size": None,
            "condition": raw.get("condition"),
        })
    return results


async def _run_apify_actor(actor_id: str, run_input: dict) -> list[dict]:
    if
