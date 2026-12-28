import os
import time
import httpx

SCRAPER_API_KEY = os.getenv("SCRAPER_API_KEY", "")
APIFY_TOKEN = os.getenv("APIFY_TOKEN", "")
EBAY_CLIENT_ID = os.getenv("EBAY_CLIENT_ID", "")
EBAY_CLIENT_SECRET = os.getenv("EBAY_CLIENT_SECRET", "")

# Optional Apify Actor IDs/slugs (override via env if you swap actors)
APIFY_GRAILED_ACTOR = os.getenv("APIFY_GRAILED_ACTOR", "")
APIFY_MERCARI_ACTOR = os.getenv("APIFY_MERCARI_ACTOR", "")
APIFY_POSHMARK_ACTOR = os.getenv("APIFY_POSHMARK_ACTOR", "parsebird~poshmark-listings-scraper")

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
    """Official eBay Browse API search (no scraper proxy needed)."""
    token = await _get_ebay_token()
    if not token:
        return []

    params = {
        "q": query,
        "sort": "newlyListed",
        "limit": "40",
    }
    if max_price is not None:
        params["filter"] = f"price:[..{max_price}],priceCurrency:USD"

    headers = {"Authorization": f"Bearer {token}"}
    async with httpx.AsyncClient(timeout=20.0) as client:
        resp = await client.get(
            "https://api.ebay.com/buy/browse/v1/item_summary/search",
            headers=headers,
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
        resp = await client.post(
            url,
            params={"token": APIFY_TOKEN},
            json=run_input,
        )
        if resp.status_code not in (200, 201):
            return []
        data = resp.json()
        return data if isinstance(data, list) else []


async def fetch_grailed(query: str, max_price: float | None = None) -> list[dict]:
    """Grailed via Apify actor (no official public API)."""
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
    """Mercari via Apify actor."""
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
    """Poshmark via Apify actor."""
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
    headers = {"x-api-key": SCRAPER_API_KEY}
    params = {"query": query, "sort": "newlyListed", "market": "us"}
    if max_price:
        params["priceMax"] = int(max_price)
    async with httpx.AsyncClient(timeout=20.0) as client:
        resp = await client.get(url, headers=headers, params=params)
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
    headers = {"x-api-key": SCRAPER_API_KEY}
    params = {"query": query, "order": "newest_first", "country": "us"}
    if max_price:
        params["price_to"] = int(max_price)
    async with httpx.AsyncClient(timeout=20.0) as client:
        resp = await client.get(url, headers=headers, params=params)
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
    import asyncio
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
