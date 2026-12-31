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

Exa is the default. Set `provider: "exa"` only to override another default or honor an explicit request.
Use `type: "deep"` only if a focused search misses important sources and a broader search could help.
`max_age_hours` controls cache age. `start_published_date` sets a publication cutoff.
Read up to 10 original URLs with `web.read_pages` as needed. Verify dates on the source.

With `provider: "google"`, keep the answer, citations and search suggestions together. Display citation links as supplied. Never fetch them.

Cite sources beside each finding. Include relevant dates. Distinguish verified facts from reported claims.
