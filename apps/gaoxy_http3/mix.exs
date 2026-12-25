defmodule GaoxyHttp3.MixProject do
  use Mix.Project

  def project do
    [
      app: :gaoxy_http3,
      version: "0.16.10",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      deps: [
        {:gaoxy_http, in_umbrella: true},
        {:elixir_quic_http3, "~> 1.0.0-rc.16"}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
