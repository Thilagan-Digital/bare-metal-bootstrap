# bare-metal-bootstrap

## 🤖 Pre-flight Rule: Claiming GitHub Issues

Before working on any GitHub issue targeting this repo:
1. Claim it, from any machine or cloud session:
   ```bash
   node ../system-docs-hub/scripts/agent-loop/run.js claim <ISSUE_NUMBER>
   ```
2. Exit 3 means another session holds it or an open PR already references it: stop and ask.
