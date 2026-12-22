## Why
The compiler VM is shared with Titan-Trader; a Snap dry run or competing staging run must not interrupt compilation.

## What Changes
Consume the reviewed Titan-Infra reservation CLI for live staging; distinguish read-only dry runs, refuse pre-existing running VM, and stop the owned VM before releasing. No production path changes.
