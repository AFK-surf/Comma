# SalixIM

Owns the IM connect and provider domain: provider manuals, API dispatch (`im_api.<provider>.<op>`), connect visibility, and provider callbacks (HTTP routing stays in `salix_web`). Agents discover IM via `im.connects_list` and `im.provider_apis_list` and read manuals through `help`.
`SalixIM.Provider` enforces role visibility identically in discovery and dispatch: Routers see `internal` and the Group's enabled external connects; Workers see `internal`, Slack `safety: read` operations and `slack.fetch_file` through router-bound connects, Feishu cloud-document operations, and only the IM writes their Task grant names. Anything else is not found or role-restricted.
