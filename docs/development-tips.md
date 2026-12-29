# Development Tips

## Check for compile-time warnings

Before opening your PR check the compilation for new compile-time warnings.

## Check for credo issues

Run `mix credo` and address the issues it reports

## Check the formatting

Run `mix format`.

## Run the tests your change affects

Run `mix test test/path/to_test.exs`, or `./test_parallel.sh` for the full suite.
See [Running the tests](sanbase-local-development.md#running-the-tests).