defmodule PhoenixKitEmails.Test.Repo do
  use Ecto.Repo,
    otp_app: :phoenix_kit_emails,
    adapter: Ecto.Adapters.Postgres

  @doc """
  Makes the calling process exit on its next `operation` (`:insert`, `:all`, …),
  as a repo call does when the pool goes away under it. Per process: other
  tests are untouched. Undo with `exit_on(nil)`.
  """
  def exit_on(operation), do: Process.put({__MODULE__, :exit_on}, operation)

  @doc """
  Runs `fun` in the calling process at its next `operation`, for a repo call
  that raises or exits with a value of its own. Undo with `run_on(nil, nil)`.
  """
  def run_on(operation, fun), do: Process.put({__MODULE__, :run_on}, {operation, fun})

  @impl true
  def default_options(operation) do
    if Process.get({__MODULE__, :exit_on}) == operation, do: exit(:noproc)

    case Process.get({__MODULE__, :run_on}) do
      {^operation, fun} -> fun.()
      _ -> :ok
    end

    []
  end
end
