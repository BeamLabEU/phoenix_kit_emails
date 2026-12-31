# Start the embedded test repo and bring it to the current PhoenixKit
# schema version, so tests exercising Settings/Integrations (e.g. B2/B4
# AWS SES credential resolution) have a real DB to round-trip against.
# Mirrors core phoenix_kit's test_helper.exs db_check; tests tagged
# :integration are excluded when no test DB is reachable.
repo_available =
  try do
    {:ok, _} = PhoenixKitEmails.Test.Repo.start_link()
    PhoenixKit.Migration.ensure_current(PhoenixKitEmails.Test.Repo, log: false)

    # ...then this package's own chain, which extends core-created tables
    # (see PhoenixKit.Modules.Emails.Migrations). Executed as raw statements
    # rather than through `up/1` because `Ecto.Migration.execute/1` needs a
    # migration runner process; `up_statements/1` is the same single source
    # `up/1` itself iterates, and every statement is idempotent.
    Enum.each(
      PhoenixKit.Modules.Emails.Migrations.up_statements(),
      &PhoenixKitEmails.Test.Repo.query!/1
    )

    Ecto.Adapters.SQL.Sandbox.mode(PhoenixKitEmails.Test.Repo, :manual)
    true
  rescue
    # Narrow on purpose. A bare `rescue e` also catches a broken support file, a
    # bad config or a compile-time error in the chain itself, and answers by
    # EXCLUDING every integration test — turning a broken suite green. Only a
    # genuine "there is no database here" is allowed to do that.
    e in [DBConnection.ConnectionError, Postgrex.Error] ->
      IO.puts("""
      \n⚠  Could not connect to test database — integration tests will be excluded.
         Run `createdb phoenix_kit_emails_test` to create it.
         Error: #{Exception.message(e)}
      """)

      false
  catch
    :exit, reason ->
      IO.puts("""
      \n⚠  Could not connect to test database — integration tests will be excluded.
         Run `createdb phoenix_kit_emails_test` to create it.
         Error: #{inspect(reason)}
      """)

      false
  end

exclude = if repo_available, do: [], else: [:integration]

# Tests for behaviour that exists in local core but not in the released pin.
# They fail against Hex because the feature isn't there yet, so the default
# run skips them:
#
#     PHOENIX_KIT_PATH=../phoenix_kit mix test --include needs_unreleased_core
#
# Currently: PhoenixKit.Migrations.ModuleChain (the shared migration-version
# reader). Delete each from the tests and this line once the pin catches up.
exclude = exclude ++ [:needs_unreleased_core]

ExUnit.start(exclude: exclude)
