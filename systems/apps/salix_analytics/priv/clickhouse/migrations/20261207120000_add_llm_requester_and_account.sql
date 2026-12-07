-- Who a call was for and the model account that served it. NULL means that
-- the call is older than the columns, or that it had none.
ALTER TABLE {{database}}.llm_call_events
  ADD COLUMN IF NOT EXISTS requester Nullable(String),
  ADD COLUMN IF NOT EXISTS model_account_id Nullable(String);

ALTER TABLE {{database}}.llm_call_events_v2
  ADD COLUMN IF NOT EXISTS requester Nullable(String),
  ADD COLUMN IF NOT EXISTS model_account_id Nullable(String);
