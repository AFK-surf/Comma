# Evalens engineering rules

Validate external input at its ownership boundary. Malformed data must fail the run before evaluation.
Keep provider-dependent schemas and fallbacks inside the owning adapter or experiment.
