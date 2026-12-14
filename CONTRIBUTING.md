# Contributing to StarRocks Installer

Thank you for contributing to `starrocks_installer`!

## Prerequisites

- **Bash 4.0+** (required for associative arrays and test suites; on macOS, install via `brew install bash` or test inside Linux/Docker/CI)
- **Python 3.8+** (for TPC-DS validation helpers and scheduling tests)

## Running Tests Locally

Before opening a pull request, verify syntax and run the offline test suites:

```bash
# 1. Shell syntax check
for f in $(find . -name '*.sh' -not -path './.git/*'); do
  bash -n "$f"
done

# 2. Bash safety & downgrade state-machine tests (Bash 4+ required)
bash tests/installer_safety_test.sh
bash tests/installer_downgrade_test.sh
bash tests/downgrade_scheduling_test.sh

# 3. Python unit & benchmark self-tests
python3 -m unittest -v tests/tpcds_load_test.py
python3 tests/tpcds_benchmark.py --self-test
```

## Pull Request Guidelines

1. **Never commit secrets or real infrastructure details**: Do not include real IP addresses, SSH credentials, database passwords, tokens, or internal cluster logs in code, configs, tests, or docs. Use RFC1918/RFC5737 placeholders (`192.168.1.x` / `192.0.2.x`) and `CHANGE_ME_PASSWORD`.
2. **Preserve safety guards**: Any changes to installation, disk mounting, upgrade, or downgrade paths must keep preflight checks non-destructive and idempotent, and include mock tests in `tests/`.
3. **Keep changes focused**: Explain what your PR changes, how you tested it, and any OS/StarRocks version assumptions.
4. **Ensure CI passes**: All GitHub Actions checks must be green before merge.
