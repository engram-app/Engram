import { expect, it } from "vitest";
import { getActiveVaultId, setTransientActiveVaultId } from "./active-vault";

it("sets the in-memory vault without storing it", () => {
	localStorage.removeItem("engram.activeVaultId");
	setTransientActiveVaultId("link-vault");
	expect(getActiveVaultId()).toBe("link-vault");
	expect(localStorage.getItem("engram.activeVaultId")).toBeNull();
});
