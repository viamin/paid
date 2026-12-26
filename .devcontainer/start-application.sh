#!/usr/bin/env bash

state_dir=tmp/dev-worker-generations

if [[ -e "$state_dir/executor-transition.json" || -L "$state_dir/executor-transition.json" ]]; then
  echo "An executor transition owns this checkout. Use its recorded operating workspace."
  exit 0
fi

if [[ -e "$state_dir/current.json" || -L "$state_dir/current.json" ]]; then
  exec ruby bin/lib/dev_worker_generations.rb --workspace "$PWD" --mode startup
fi

exec bin/setup
