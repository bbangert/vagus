defmodule VagusPlatform.MixProject do
  use Mix.Project

  @app :vagus_platform
  @version "0.18.0"
  @all_targets [:rpi3_64, :dragon_q6a, :rubik_pi3, :rock_4d, :ha_green, :recomputer_rk3576]

  def project do
    [
      # Spelled out, not `@app`: argus_beam's design review finds an
      # umbrella's apps by reading each apps/*/mix.exs for a literal atom
      # after the app key, and skips an app named through an attribute.
      app: :vagus_platform,
      version: @version,
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      archives: [nerves_bootstrap: "~> 1.16"],
      listeners: listeners(Mix.target(), Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [{@app, release()}]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  #
  # No `mod:` here — this app carries release/target machinery only. Its
  # supervision tree lives entirely in `:vagus` (`Vagus.Application`),
  # started automatically as a normal application dependency (see `deps/0`
  # below) once the release boots; a `VagusPlatform.Application` with no
  # children of its own would just be indirection.
  def application do
    [
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # The engine-supervision app, and (eventually) the supervisor API.
      {:vagus, in_umbrella: true},

      # Dependencies for all targets
      {:nerves, "~> 1.13", runtime: false},
      {:shoehorn, "~> 0.9.1"},
      {:ring_logger, "~> 0.11.0"},
      {:toolshed, "~> 0.5.0"},

      # Dependencies for all targets except :host
      {:nerves_pack, "~> 0.7.1", targets: @all_targets},

      # Vagus-owned Nerves systems (nerves_system_vagus repo), consumed as
      # local path dependencies. Named `nerves_system_<target>` (not
      # `nerves_system_vagus_<target>`) — the repo follows the bare
      # `nerves_system_<target>` convention. Path deps never enter mix.lock,
      # so the two entries can't conflict; each is scoped by `targets:`, so
      # only the selected board's system is fetched/compiled.
      {:nerves_system_rpi3_64,
       path: "../../../nerves_system_vagus/rpi3_64",
       runtime: false,
       targets: :rpi3_64,
       nerves: [compile: true]},
      {:nerves_system_dragon_q6a,
       path: "../../../nerves_system_vagus/dragon_q6a",
       runtime: false,
       targets: :dragon_q6a,
       nerves: [compile: true]},
      {:nerves_system_rubik_pi3,
       path: "../../../nerves_system_vagus/rubik_pi3",
       runtime: false,
       targets: :rubik_pi3,
       nerves: [compile: true]},
      {:nerves_system_rock_4d,
       path: "../../../nerves_system_vagus/rock_4d",
       runtime: false,
       targets: :rock_4d,
       nerves: [compile: true]},
      {:nerves_system_ha_green,
       path: "../../../nerves_system_vagus/ha_green",
       runtime: false,
       targets: :ha_green,
       nerves: [compile: true]},
      {:nerves_system_recomputer_rk3576,
       path: "../../../nerves_system_vagus/recomputer_rk3576",
       runtime: false,
       targets: :recomputer_rk3576,
       nerves: [compile: true]}
    ]
  end

  def release do
    [
      overwrite: true,
      # Erlang distribution is not started automatically.
      # See https://nerves-pack.hexdocs.pm/readme.html#erlang-distribution
      #
      # Random per build, not "#{@app}_cookie": that value is derived from a
      # name in a public repo, so it would be a published secret the moment any
      # board went distributed. Defence in depth only — `Vagus.Dist.enable/0`
      # calls `:erlang.set_cookie/1` with a freshly minted value immediately
      # after `net_kernel` starts and verifies it took, so whatever is baked
      # here is overridden before anything can authenticate against it.
      # Nothing in the release, OTA, or CI path reads it.
      cookie: Base.url_encode64(:crypto.strong_rand_bytes(40)),
      include_erts: &Nerves.Release.erts/0,
      steps: [&Nerves.Release.init/1, :assemble],
      strip_beams: Mix.env() == :prod or [keep: ["Docs"]]
    ]
  end

  # Uncomment the following line if using Phoenix > 1.8.
  # defp listeners(:host, :dev), do: [Phoenix.CodeReloader]
  defp listeners(_, _), do: []
end
