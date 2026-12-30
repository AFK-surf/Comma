---
name: search
description: Perform online searches and web content extraction with web.search and web.read_pages.
---

# Search

Use this skill whenever the user asks for online search, current information, web research, source discovery, article/page reading, or source-backed extraction.

## Workflow

1. Call `web.search` with a specific query.
2. Use the returned titles, URLs, snippets, and source dates to decide which sources matter.
3. When snippets are not enough, call `web.read_pages` with up to 10 selected URLs.
4. Give the final answer with source titles/URLs and relevant dates.

## Tool Shapes

`web.search`:

```json
{
  "query": "specific search query",
  "include_domains": ["news.example.org"],
  "start_published_date": "2026-01-01",
  "limit": 8
}
```

Only `query` is required. Results include publication dates when available.
Use `limit` for 1 to 10 results (default 5). Use `include_domains` for 1 to 10 hostnames without schemes
or paths. Use `start_published_date` for a UTC date or an ISO 8601 timestamp
with a time zone.

`web.read_pages`:

```json
{ "urls": ["https://example.com/a", "https://example.com/b"] }
```

## Monitor public sources

- Search the name, local aliases and official domain in separate queries as needed. Try local category terms for titles that omit the name. For videos, follow the YouTube skill.
- Use a publication cutoff for recent items. Keep one rolling search without a cutoff for late or undated results. Check dates and identity on the original page.

### App market activity

In the internal runtime, read the schema with `help({"tool":"asc.public_market"})`.
If the tool is unavailable, record the coverage gap.
For App Store charts, use `action: "category_rankings"` with the target country and app ID.
Use `genre_id: "all"` for the overall chart or omit it for the app's primary category.
Check the device, chart type, and category.

## Guidance

- Use targeted queries with names, dates, product versions, locations, or source types when relevant.
- For recent or changing topics, include current-year or date terms and compare publication dates.
- Prefer primary or official sources for legal, medical, financial, security, software/API, and policy questions.
- Use `web.read_pages` when the user asks for details from pages, when snippets are inconclusive, or when source-backed summaries require full text.
- If web tools report that Exa is not configured, tell the user the blocker instead of inventing an answer.
