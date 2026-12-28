import statistics

def evaluate_deal(price: float, baseline_prices: list[float], condition: str = "") -> tuple[float, float]:
    """
    Returns (deal_score: 0-100, discount_pct: float).
    """
    # Filter out "$1 / message for price" ISO bait listings
    if price <= 3.0:
        return 0.0, 0.0

    # Need at least 5 data points to establish a reliable market median
    if len(baseline_prices) < 5:
        return 50.0, 0.0

    median_price = statistics.median(baseline_prices)
    if median_price <= 0:
        return 0.0, 0.0

    discount_pct = ((median_price - price) / median_price) * 100.0

    # Ignore items priced above market median
    if discount_pct <= 5.0:
        return max(0.0, 40.0 + discount_pct), round(discount_pct, 1)

    # Base score scales up to 85 for a 50%+ discount
    score = min(85.0, 40.0 + (discount_pct * 0.9))

    # Condition bonus
    cond_lower = (condition or "").lower()
    if any(tag in cond_lower for tag in ["new", "nwt", "bnwt", "very good"]):
        score += 15.0
    elif "good" in cond_lower:
        score += 7.0

    return round(min(100.0, score), 1), round(discount_pct, 1)
