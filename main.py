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
    if not APIFY_TOKEN or not actor_id:
        return []
    url = f"https://api.apify.com/v2/acts/{actor_id}/run-sync-get-dataset-items"
    async with httpx.AsyncClient(timeout=60.0) as client:
        resp = await client.post(url, params={"token": APIFY_TOKEN}, json=run_input)
        if resp.status_code not in (200, 201):
            return []
        data = resp.json()
        return data if isinstance(data, list) else []


async def fetch_grailed(query: str, max_price: float | None = None) -> list[dict]:
    rows = await _run_apify_actor(
        APIFY_GRAILED_ACTOR,
        {"query": query, "maxPrice": max_price, "sold": False},
    )
    results = []
    for raw in rows:
        try:
            price = float(raw.get("price", 0))
        except (TypeError, ValueError):
            continue
        item_id = str(raw.get("id") or raw.get("url") or "")
        results.append({
            "id": f"grailed_{item_id}",
            "platform": "Grailed",
            "query": query,
            "title": (raw.get("title") or query)[:80],
            "price": price,
            "currency": raw.get("currency", "USD"),
            "url": raw.get("url", ""),
            "image_url": raw.get("imageUrl") or raw.get("image_url"),
            "size": raw.get("size"),
            "condition": raw.get("condition"),
        })
    return results


async def fetch_mercari(query: str, max_price: float | None = None) -> list[dict]:
    rows = await _run_apify_actor(
        APIFY_MERCARI_ACTOR,
        {"searchQuery": query, "maxPrice": max_price},
    )
    results = []
    for raw in rows:
        try:
            price = float(raw.get("price", 0))
        except (TypeError, ValueError):
            continue
        item_id = str(raw.get("id") or raw.get("itemId") or "")
        results.append({
            "id": f"mercari_{item_id}",
            "platform": "Mercari",
            "query": query,
            "title": (raw.get("name") or raw.get("title") or query)[:80],
            "price": price,
            "currency": "USD",
            "url": raw.get("url", ""),
            "image_url": raw.get("photo") or raw.get("imageUrl"),
            "size": raw.get("size"),
            "condition": raw.get("itemCondition") or raw.get("condition"),
        })
    return results


async def fetch_poshmark(query: str, max_price: float | None = None) -> list[dict]:
    rows = await _run_apify_actor(
        APIFY_POSHMARK_ACTOR,
        {"query": query, "maxPrice": max_price},
    )
    results = []
    for raw in rows:
        try:
            price = float(raw.get("price", 0))
        except (TypeError, ValueError):
            continue
        item_id = str(raw.get("id") or raw.get("listingId") or "")
        results.append({
            "id": f"poshmark_{item_id}",
            "platform": "Poshmark",
            "query": query,
            "title": (raw.get("title") or query)[:80],
            "price": price,
            "currency": "USD",
            "url": raw.get("url", ""),
            "image_url": raw.get("pictureUrl") or raw.get("imageUrl"),
            "size": raw.get("size"),
            "condition": raw.get("condition"),
        })
    return results


async def fetch_depop(query: str, max_price: float | None = None) -> list[dict]:
    if not SCRAPER_API_KEY:
        return []
    url = "https://api.scrapebadger.com/v1/depop/search"
    params = {"query": query, "sort": "newlyListed", "market": "us"}
    if max_price:
        params["priceMax"] = int(max_price)

    async with httpx.AsyncClient(timeout=20.0) as client:
        resp = await client.get(url, headers={"x-api-key": SCRAPER_API_KEY}, params=params)
        if resp.status_code != 200:
            return []
        data = resp.json()

    results = []
    for raw in data.get("items", []):
        slug = raw.get("slug", "")
        results.append({
            "id": f"depop_{raw.get('id', slug)}",
            "platform": "Depop",
            "query": query,
            "title": raw.get("description", "")[:80].strip() or query,
            "price": float(raw.get("price", {}).get("priceAmount", 0)),
            "currency": raw.get("price", {}).get("currencyName", "USD"),
            "url": f"https://www.depop.com/products/{slug}/",
            "image_url": (raw.get("pictures") or [{}])[0].get("url"),
            "size": raw.get("size"),
            "condition": raw.get("condition"),
        })
    return results


async def fetch_vinted(query: str, max_price: float | None = None) -> list[dict]:
    if not SCRAPER_API_KEY:
        return []
    url = "https://api.scrapebadger.com/v1/vinted/search"
    params = {"query": query, "order": "newest_first", "country": "us"}
    if max_price:
        params["price_to"] = int(max_price)

    async with httpx.AsyncClient(timeout=20.0) as client:
        resp = await client.get(url, headers={"x-api-key": SCRAPER_API_KEY}, params=params)
        if resp.status_code != 200:
            return []
        data = resp.json()

    results = []
    for raw in data.get("items", []):
        item_id = str(raw.get("id", ""))
        results.append({
            "id": f"vinted_{item_id}",
            "platform": "Vinted",
            "query": query,
            "title": raw.get("title", query),
            "price": float(raw.get("price", 0)),
            "currency": raw.get("currency", "USD"),
            "url": raw.get("url", f"https://www.vinted.com/items/{item_id}"),
            "image_url": raw.get("photo", {}).get("url"),
            "size": raw.get("size_title"),
            "condition": raw.get("status"),
        })
    return results


async def fetch_all_platforms(query: str, max_price: float | None = None) -> list[dict]:
    batches = await asyncio.gather(
        fetch_ebay(query, max_price),
        fetch_depop(query, max_price),
        fetch_vinted(query, max_price),
        fetch_grailed(query, max_price),
        fetch_mercari(query, max_price),
        fetch_poshmark(query, max_price),
        return_exceptions=True,
    )
    merged = []
    for batch in batches:
        if isinstance(batch, list):
            merged.extend(batch)
    return merged


# ==============================================================================
# NOTIFICATIONS & POLLING WORKER
# ==============================================================================
async def send_push_alert(item: dict):
    if not NTFY_TOPIC:
        return
    msg = (
        f"[{item['platform']}] ${item['price']:.0f} ({item['discount_pct']}% below avg)\n"
        f"{item['title']}\nSize: {item.get('size') or 'N/A'}"
    )
    async with httpx.AsyncClient(timeout=10.0) as client:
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

        items = await fetch_all_platforms(q, max_p)

        for item in items:
            if item["price"] <= 3.0 or await is_seen(item["id"]):
                continue

            platform = item["platform"]
            baseline = await get_historical_prices(platform, q)
            score, discount_pct = evaluate_deal(item["price"], baseline, item.get("condition", ""))

            await record_price(platform, q, item["price"])

            item["deal_score"] = score
            item["discount_pct"] = discount_pct

            if score >= min_score:
                await save_deal(item)
                await send_push_alert(item)


# ==============================================================================
# FASTAPI APP & ENDPOINTS
# ==============================================================================
scheduler = AsyncIOScheduler()


@asynccontextmanager
async def lifespan(app: FastAPI):
    await init_db()
    scheduler.add_job(poll_marketplaces, "interval", minutes=2, id="poller")
    scheduler.start()
    yield
    scheduler.shutdown()


app = FastAPI(title="P10finder API", lifespan=lifespan)


class WatchItem(BaseModel):
    query: str
    max_price: float | None = None
    min_score: float = 65.0


@app.get("/health")
async def health():
    return {"status": "ok"}


@app.get("/deals")
async def list_deals(min_score: float = 60.0, limit: int = 
