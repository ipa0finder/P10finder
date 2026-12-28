import aiosqlite
from datetime import datetime, timezone

DB_PATH = "deals.db"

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

async def get_historical_prices(query: str, limit: int = 100) -> list[float]:
    async with aiosqlite.connect(DB_PATH) as db:
        cursor = await db.execute(
            "SELECT price FROM price_history WHERE query = ? ORDER BY id DESC LIMIT ?",
            (query.lower(), limit)
        )
        rows = await cursor.fetchall()
        return [row[0] for row in rows]

async def record_price(query: str, price: float):
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute(
            "INSERT INTO price_history (query, price, recorded_at) VALUES (?, ?, ?)",
            (query.lower(), price, datetime.now(timezone.utc).isoformat())
        )
        await db.commit()

async def save_deal(item: dict):
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute("""
            INSERT OR IGNORE INTO listings 
            (id, platform, query, title, price, currency, url, image_url, size, condition, deal_score, discount_pct, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, (
            item["id"], item["platform"], item["query"], item["title"],
            item["price"], item["currency"], item["url"], item.get("image_url"),
            item.get("size"), item.get("condition"), item["deal_score"],
            item["discount_pct"], datetime.now(timezone.utc).isoformat()
        ))
        await db.commit()

async def get_recent_deals(limit: int = 50, min_score: float = 0.0) -> list[dict]:
    async with aiosqlite.connect(DB_PATH) as db:
        db.row_factory = aiosqlite.Row
        cursor = await db.execute(
            "SELECT * FROM listings WHERE deal_score >= ? ORDER BY created_at DESC LIMIT ?",
            (min_score, limit)
        )
        rows = await cursor.fetchall()
        return [dict(row) for row in rows]
