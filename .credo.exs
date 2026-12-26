%{
  configs: [
    %{
      name: "default",
      strict: true,
      files: %{included: ["lib/", "test/", "config/", "mix.exs"], excluded: []},
      checks: %{extra: [{Credo.Check.Readability.MaxLineLength, max_length: 100}]}
    }
  ]
}
