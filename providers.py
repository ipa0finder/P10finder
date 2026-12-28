import os
import httpx

SCRAPER_API_KEY = os.getenv("SCRAPER_API_KEY", "")

async def fetch_depop(query: str, max_price: float | None = None) -> list[dict]:
    """
    Fetches newest Depop listings via a managed scraper API (e.g., ScrapeBadger / Apify)
    to bypass Cloudflare TLS fingerprinting.
    """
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
    """
    Fetches newest Vinted listings via managed scraper API or proxy-routed catalog endpoint.
    """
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
