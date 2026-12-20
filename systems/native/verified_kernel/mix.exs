defmodule SalixVerifiedKernel.MixProject do
  use Mix.Project

  def project do
    [
      app: :salix_verified_kernel,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: []
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]
end
