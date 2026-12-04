defmodule Engram.Auth.EmailNormalizer do
  @moduledoc """
  Normalize email addresses so provider-specific aliasing rules (Gmail dotted
  aliases, plus-addressing) collapse to a single canonical form. Used at
  signup to prevent multi-account farming (pricing-v2 §A).
  """

  # Each entry: domain => {canonical_domain, strip_dots?}. Every listed
  # provider supports plus-addressing, so plus tags are always stripped.
  @providers %{
    "gmail.com" => {"gmail.com", true},
    "googlemail.com" => {"gmail.com", true},
    "fastmail.com" => {"fastmail.com", false},
    "fastmail.fm" => {"fastmail.fm", false},
    "protonmail.com" => {"protonmail.com", false},
    "proton.me" => {"proton.me", false},
    "pm.me" => {"pm.me", false},
    "icloud.com" => {"icloud.com", false},
    "me.com" => {"me.com", false},
    "mac.com" => {"mac.com", false}
  }

  @spec normalize(String.t()) :: String.t()
  def normalize(email) when is_binary(email) do
    email = email |> String.trim() |> Engram.Casefold.downcase()

    case String.split(email, "@", parts: 2) do
      [local, domain] -> apply_rules(local, domain)
      _ -> email
    end
  end

  @spec same_identity?(String.t(), String.t()) :: boolean()
  def same_identity?(a, b) when is_binary(a) and is_binary(b) do
    normalize(a) == normalize(b)
  end

  defp apply_rules(local, domain) do
    case Map.fetch(@providers, domain) do
      {:ok, {canonical_domain, strip_dots?}} ->
        local
        |> strip_plus()
        |> maybe_strip_dots(strip_dots?)
        |> Kernel.<>("@" <> canonical_domain)

      :error ->
        local <> "@" <> domain
    end
  end

  defp strip_plus(local), do: local |> String.split("+", parts: 2) |> hd()

  defp maybe_strip_dots(local, true), do: String.replace(local, ".", "")
  defp maybe_strip_dots(local, false), do: local
end
