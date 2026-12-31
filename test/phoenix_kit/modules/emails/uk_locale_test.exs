defmodule PhoenixKit.Modules.Emails.UkLocaleTest do
  @moduledoc """
  Pins the Ukrainian (`uk`) catalogue: the same msgid set as `default.pot`, no
  empty or fuzzy entries, the `%{...}` bindings of each msgid, three plural
  forms, and live lookups through the module's own backend.
  """

  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Emails.Gettext, as: EmailsGettext

  @gettext_dir Application.app_dir(:phoenix_kit_emails, "priv/gettext")
  @pot_path Path.join(@gettext_dir, "default.pot")
  @uk_path Path.join([@gettext_dir, "uk", "LC_MESSAGES", "default.po"])

  defp po(path), do: Expo.PO.parse_file!(path)

  defp id(%Expo.Message.Singular{msgid: msgid}), do: IO.iodata_to_binary(msgid)
  defp id(%Expo.Message.Plural{msgid: msgid}), do: IO.iodata_to_binary(msgid)

  defp translations(%Expo.Message.Singular{msgstr: str}), do: [IO.iodata_to_binary(str)]

  defp translations(%Expo.Message.Plural{msgstr: forms}),
    do: Enum.map(forms, fn {_index, str} -> IO.iodata_to_binary(str) end)

  defp bindings(text) do
    ~r/%\{\w+\}/ |> Regex.scan(text) |> List.flatten() |> Enum.uniq() |> Enum.sort()
  end

  defp source_bindings(%Expo.Message.Singular{} = message), do: bindings(id(message))

  defp source_bindings(%Expo.Message.Plural{msgid_plural: plural} = message),
    do: bindings(id(message) <> IO.iodata_to_binary(plural))

  defp t(msgid, bindings \\ %{}) do
    Gettext.with_locale(EmailsGettext, "uk", fn ->
      Gettext.dgettext(EmailsGettext, "default", msgid, bindings)
    end)
  end

  describe "uk catalogue" do
    test "has exactly the msgids of default.pot" do
      pot_ids = po(@pot_path).messages |> MapSet.new(&id/1)
      uk_ids = po(@uk_path).messages |> MapSet.new(&id/1)

      assert MapSet.size(pot_ids) > 0
      assert MapSet.difference(pot_ids, uk_ids) == MapSet.new()
      assert MapSet.difference(uk_ids, pot_ids) == MapSet.new()
    end

    test "has no empty msgstr and no fuzzy entries" do
      messages = po(@uk_path).messages

      empty = for message <- messages, "" in translations(message), do: id(message)

      fuzzy =
        for message <- messages, Enum.any?(message.flags, &("fuzzy" in &1)), do: id(message)

      assert empty == []
      assert fuzzy == []
    end

    test "keeps the %{...} bindings of every msgid, in every plural form" do
      broken =
        for message <- po(@uk_path).messages,
            translation <- translations(message),
            bindings(translation) != source_bindings(message),
            do: {id(message), translation}

      assert broken == []
    end

    test "declares three plural forms and gives each plural msgid all of them" do
      catalogue = po(@uk_path)

      assert [header] = Expo.Messages.get_header(catalogue, "Plural-Forms")
      assert {:ok, plural_forms} = Expo.PluralForms.parse(header)
      assert plural_forms.nplurals == 3

      index = &Expo.PluralForms.index(plural_forms, &1)

      for n <- [1, 21, 101], do: assert(index.(n) == 0, "n=#{n}")
      for n <- [2, 3, 4, 22, 24, 102], do: assert(index.(n) == 1, "n=#{n}")
      for n <- [0, 5, 11, 12, 14, 20, 25, 111], do: assert(index.(n) == 2, "n=#{n}")

      for %Expo.Message.Plural{} = message <- catalogue.messages do
        assert length(translations(message)) == 3, id(message)
      end
    end
  end

  describe "lookups through the module's backend" do
    test "resolves known strings in Ukrainian" do
      assert t("Emails") == "Листи"
      assert t("Blocklist") == "Блок-лист"
      assert t("Delivered") == "Доставлено"
      assert t("Bounced") == "Повернуто"

      assert t(
               "Test email to %{recipient} handed to the send queue; it goes out when the queue runs.",
               %{recipient: "a@example.com"}
             ) =~ "a@example.com"
    end

    test "picks the plural form by count" do
      sentence = fn count ->
        Gettext.with_locale(EmailsGettext, "uk", fn ->
          Gettext.dngettext(
            EmailsGettext,
            "default",
            "%{count} active integration",
            "%{count} active integrations",
            count
          )
        end)
      end

      assert sentence.(1) == "1 активна інтеграція"
      assert sentence.(3) == "3 активні інтеграції"
      assert sentence.(5) == "5 активних інтеграцій"
      assert sentence.(21) == "21 активна інтеграція"
    end
  end
end
