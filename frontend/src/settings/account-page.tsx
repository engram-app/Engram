import { useT } from "@/i18n/locale-provider";
import { AppearanceSection } from "./account/appearance-section";
import { CommunitySection } from "./account/community-section";
import { ConnectedAccountsSection } from "./account/connected-accounts-section";
import { DangerZoneSection } from "./account/danger-zone-section";
import { EmailSection } from "./account/email-section";
import { ExportSection } from "./account/export-section";
import { LanguageSection } from "./account/language-section";
import { PasswordSection } from "./account/password-section";
import { PrivacySection } from "./account/privacy-section";
import { ProfileSection } from "./account/profile-section";
import { SessionsSection } from "./account/sessions-section";

// OAuth providers enabled on this Clerk instance. Confirm against the instance
// before adjusting (see note below).
const OAUTH_PROVIDERS = ["oauth_google", "oauth_github", "oauth_discord"] as const;

export default function AccountPage() {
	const { t } = useT();
	return (
		<article className="space-y-6">
			<header>
				<h1 className="font-semibold text-foreground text-xl">{t("Account")}</h1>
				<p className="mt-1 text-muted-foreground text-sm">
					{t("Manage your profile, security, and active sessions.")}
				</p>
			</header>
			<ProfileSection />
			<AppearanceSection />
			<LanguageSection />
			<EmailSection />
			<PasswordSection />
			<ConnectedAccountsSection providers={[...OAUTH_PROVIDERS]} />
			<CommunitySection />
			<SessionsSection />
			<PrivacySection />
			<ExportSection />
			<DangerZoneSection />
		</article>
	);
}
