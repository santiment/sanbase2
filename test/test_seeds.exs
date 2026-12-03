IO.puts("Running test seeds")

IO.puts("Loading the metric registry dump...")

alias Sanbase.Metric.Registry.Dump

{:ok, plan} = Dump.default_dir() |> Dump.read_dir!() |> Dump.load!()

IO.puts(
  "Finished loading the metric registry dump. Loaded #{plan.dump_counts["metric_registry"]} metrics."
)

IO.puts("Seeding metric vocabulary tags...")

:ok = Sanbase.Metric.Tag.seed_vocabulary_tags()

# The SQL load emits no registry event, so refresh the cached terms.
:ok = Sanbase.Metric.Registry.refresh_stored_terms()
