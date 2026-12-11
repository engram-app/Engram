defmodule Engram.Repo.Migrations.AddRequesterIpToDeviceAuthorizationsExpand do
  use Ecto.Migration

  # phase/expand. One nullable text column, no backfill, no index, on a table
  # of short-lived rows (deleted an hour after their 5-minute expiry).
  #
  # The IP that started a device flow, so /link can tell the approving user
  # whether the link was started from their own network: a link started
  # elsewhere and sent to them is RFC 8628 §5.4 remote phishing. Never shown;
  # only compared. NULL (rows from before this, or N-1 code) means unknown.
  def up do
    alter table(:device_authorizations) do
      add_if_not_exists :requester_ip, :text
    end
  end

  def down do
    alter table(:device_authorizations) do
      remove_if_exists :requester_ip, :text
    end
  end
end
