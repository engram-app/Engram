import { useInfiniteQuery } from "@tanstack/react-query";
import { api } from "@/api/client";

const FIRST_PAGE = 5;
const NEXT_PAGE = 20;

/** One change in what can reach the account (`GET /security-events`). */
export interface SecurityEvent {
	id: string;
	/** A string: a newer backend may send kinds this build does not know. */
	kind: string;
	/** The app, device or key; null when it had no name. */
	name: string | null;
	/** What a `connection_revoked` was. */
	connection: "app" | "device" | null;
	inserted_at: string;
}

export interface SecurityEventsPage {
	events: SecurityEvent[];
	next_cursor: string | null;
}

/** The account's recent access changes, newest first. Under `["connections"]`,
 *  so every connect, new key and revoke refreshes it with the lists above it. */
export function useSecurityEvents() {
	return useInfiniteQuery({
		queryKey: ["connections", "security-events"],
		queryFn: ({ pageParam }) =>
			api.get<SecurityEventsPage>(
				pageParam
					? `/security-events?limit=${NEXT_PAGE}&cursor=${encodeURIComponent(pageParam)}`
					: `/security-events?limit=${FIRST_PAGE}`,
			),
		initialPageParam: "",
		getNextPageParam: (last) => last.next_cursor,
	});
}
