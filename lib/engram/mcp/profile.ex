defmodule Engram.MCP.Profile do
  @moduledoc """
  Tells ChatGPT which Engram account a connection is, so a user can connect
  several and tell them apart (`openai/profile`,
  https://developers.openai.com/plugins/build/auth#support-multiple-accounts).

  No email and no name: a hashed id, and the first vault's name as the label,
  which `list_vaults` already returns. ChatGPT can refuse to connect an account
  whose profile is invalid, so this has its own flag, `mcp_profile`, default off.
  """

  @spec enabled?() :: boolean()
  def enabled?, do: Engram.ServiceConfig.get(:mcp_profile, false) == true

  @doc "The `get_account` handler, over the credential's `vaults`."
  def get(user, vaults, _args) do
    # Never change this input: ChatGPT would see every account as a new one.
    id = "acct_" <> binary_part(Engram.Crypto.sha256_hex("openai-profile:#{user.id}"), 0, 32)
    vault = Enum.find(vaults, & &1.is_default) || List.first(vaults)

    # A name that could not be decrypted is nil: left out, as OpenAI asks.
    payload =
      case vault do
        %{name: name} when is_binary(name) -> %{"id" => id, "nickname" => name}
        _ -> %{"id" => id}
      end

    {:ok, Engram.Json.encode!(payload), payload}
  end
end
