IO.puts("Running test seeds")

IO.puts("Loading the metric registry dump...")

alias Sanbase.Metric.Registry.Dump

# The test database is disposable, so the dump replaces the dumped tables on every
# run without asking. Dump.load!/2 refuses anything but a local database.
{:ok, plan} = Dump.default_dir() |> Dump.read_dir!() |> Dump.load!()

IO.puts(
  "Finished loading the metric registry dump. Loaded #{plan.dump_counts["metric_registry"]} metrics."
)

IO.puts("Seeding metric vocabulary tags...")

:ok = Sanbase.Metric.Tag.seed_vocabulary_tags()

# The seeds and the tests run in the same VM. The dump load and the tag seeding are
# plain SQL and emit no registry event, so refresh what was computed or cached before
# them (e.g. at boot).
:ok = Sanbase.Metric.Registry.refresh_stored_terms()
