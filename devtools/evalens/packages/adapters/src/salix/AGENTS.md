# Salix integration evaluation adapter

Use tenant credentials and a fresh group and router. Never call administrative endpoints, put secrets in a dataset, or return credentials in a materialization response. Bound every wait.
Scope integration access to the new group. Keep shared catalog state and source grants intact during teardown.
Claim logical OAuth aliases by compare-and-set. Compensate only state created by the failed request.
Register IM discovery before sending materialization. Reconcile IM connects before deleting Agents or the group.
Keep the group when IM cleanup is unconfirmed. Report the infrastructure failure.
Use concurrent live evaluation only when the same Slack app supports concurrent group connects.
