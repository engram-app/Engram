defmodule Engram.Legal.InForceTest do
  use ExUnit.Case, async: true

  alias Engram.Legal
  alias Engram.Legal.TermsVersion

  # The one "is this version in force" rule. Retain's ctm_ id
  # (Engram.Billing.retain_customer_id/2) and identified analytics
  # (Engram.Analytics.PersonProperties) both gate on it.
  @today ~D[2026-12-19]

  test "a missing version is never in force" do
    refute Legal.in_force?(nil, @today)
  end

  test "a version with no effective_date is in force at once" do
    assert Legal.in_force?(%TermsVersion{effective_date: nil}, @today)
  end

  test "in force on and after its effective_date, not before" do
    assert Legal.in_force?(%TermsVersion{effective_date: @today}, @today)
    assert Legal.in_force?(%TermsVersion{effective_date: Date.add(@today, -1)}, @today)
    refute Legal.in_force?(%TermsVersion{effective_date: Date.add(@today, 1)}, @today)
  end
end
