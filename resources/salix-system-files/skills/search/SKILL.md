---
name: search
description: Search the web and read public pages with web.search and web.read_pages.
---

# Search

Read the authoritative source directly when you know it. Otherwise, start with one specific `web.search` query.
Keep private details out of public queries. Stop when the evidence answers the question in enough detail.

If a material gap remains, use a clue from the results to check that gap.
Seek independent evidence when sources disagree. Stop when another check is unlikely to change the answer.
Report any gaps or errors.

Use `type: "deep"` only if a focused search misses important sources and a broader search could help.
Pass a verbatim page token in `include_text`, such as a full domain or `id<digits>`.
Do not strip URL prefixes into bare digits.
`max_age_hours` controls cache age. `start_published_date` sets a publication cutoff.
Read up to 10 original URLs with `web.read_pages` as needed. Verify dates on the source.

Cite sources beside each finding. Include relevant dates. Distinguish verified facts from reported claims.
