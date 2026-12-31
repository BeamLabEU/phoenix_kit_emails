defmodule PhoenixKit.Modules.Emails.ObanUniqueStatesTest do
  @moduledoc """
  Every unique worker lists its `states:`, and never `:suspended`. An Oban
  schema below v14 has no such state, so the uniqueness query of an insert that
  names it fails, and the job (a cron entry included) is never queued. Oban's
  default and its named groups (`:incomplete`, `:all`, ...) all contain it.
  """
  use ExUnit.Case, async: true

  test "no worker's uniqueness names the :suspended state" do
    {:ok, modules} = :application.get_key(:phoenix_kit_emails, :modules)

    unique_workers =
      for module <- modules,
          Code.ensure_loaded?(module),
          function_exported?(module, :__opts__, 0),
          unique = Keyword.get(module.__opts__(), :unique),
          do: {module, unique}

    assert PhoenixKit.Modules.Emails.RetentionWorker in Keyword.keys(unique_workers)
    assert PhoenixKit.Modules.Emails.ArchiveWorker in Keyword.keys(unique_workers)

    for {module, unique} <- unique_workers do
      states = unique[:states]

      assert is_list(states), "#{inspect(module)} must list its unique states"
      refute :suspended in states, "#{inspect(module)} names :suspended"
    end
  end
end
