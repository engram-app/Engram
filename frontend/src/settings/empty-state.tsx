/** A settings section's "nothing here" box. */
export function EmptyState({ text }: { text: string }) {
	return (
		<section className="rounded-lg border-2 border-input border-dashed p-8 text-center">
			<p className="text-muted-foreground text-sm">{text}</p>
		</section>
	);
}
