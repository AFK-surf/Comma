#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mix format --check-formatted mix.exs 'lib/**/*.ex' 'test/**/*.exs'
mix compile --warnings-as-errors
mix test
