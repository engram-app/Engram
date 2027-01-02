# Changelog

## [0.142.0](https://github.com/engram-app/Engram/compare/0.141.0...0.142.0) (2027-01-02)


### Features

* **billing:** add the Personal plan ([#3522](https://github.com/engram-app/Engram/issues/3522)) ([e8786c0](https://github.com/engram-app/Engram/commit/e8786c0cb2896d963f20432c5bac881e7b99b12c))


### Bug Fixes

* **billing:** show real plan change amounts ([#3524](https://github.com/engram-app/Engram/issues/3524)) ([441d41e](https://github.com/engram-app/Engram/commit/441d41ec7ffc82e1e4ff37b37b287b8e9efa02bc))

## [0.141.0](https://github.com/engram-app/Engram/compare/0.140.2...0.141.0) (2027-01-01)


### Features

* Claude plugin and ChatGPT listing for skills ([#3521](https://github.com/engram-app/Engram/issues/3521)) ([a8a9095](https://github.com/engram-app/Engram/commit/a8a9095ae712f06a65ac9f438db6822eb0bbb647))
* clear empty folders in over-limit vaults ([#3503](https://github.com/engram-app/Engram/issues/3503)) ([a7b26f3](https://github.com/engram-app/Engram/commit/a7b26f310a458aff1606cd83c48e597a4e0e2955))
* empty old stored note text (off) ([#3511](https://github.com/engram-app/Engram/issues/3511)) ([9839a77](https://github.com/engram-app/Engram/commit/9839a770e3a26b47ea461c0a441fcef5ef5b2999))
* keep trashed vectors for a set time ([#3510](https://github.com/engram-app/Engram/issues/3510)) ([73078d2](https://github.com/engram-app/Engram/commit/73078d2193eb04f38564dc11d6fa5687b94e2ce4))
* notes stop storing a folder copy (off) ([#3517](https://github.com/engram-app/Engram/issues/3517)) ([c609460](https://github.com/engram-app/Engram/commit/c60946083b55275dda133be0814595b33e0d3d8b))
* repair listed notes with two texts (off) ([#3514](https://github.com/engram-app/Engram/issues/3514)) ([ec0bb53](https://github.com/engram-app/Engram/commit/ec0bb53132212a549a917338840a3b84f753ab6e))
* scoped keys for the vector DB ([#3507](https://github.com/engram-app/Engram/issues/3507)) ([65c14cf](https://github.com/engram-app/Engram/commit/65c14cfea6620e337d2e2417f287c24ca0f08aac))
* self-host reaches the current notes shape ([#3520](https://github.com/engram-app/Engram/issues/3520)) ([66b4d4f](https://github.com/engram-app/Engram/commit/66b4d4f46c7b0e749e4266d10b6e98db2f54f722))
* support a two-server vector DB ([#3508](https://github.com/engram-app/Engram/issues/3508)) ([782742a](https://github.com/engram-app/Engram/commit/782742a2c534fac4d2a855af51004a778de87783))
* test the AI skills, cut eight to six ([#3512](https://github.com/engram-app/Engram/issues/3512)) ([135cd20](https://github.com/engram-app/Engram/commit/135cd20a1f5373694a0494c65565499cd4373adb))


### Bug Fixes

* read vector collection before creating it ([#3515](https://github.com/engram-app/Engram/issues/3515)) ([c9d660f](https://github.com/engram-app/Engram/commit/c9d660f7e3ac93a797319c7d9f0f32c159d23e33))

## [0.140.2](https://github.com/engram-app/Engram/compare/0.140.1...0.140.2) (2027-01-01)


### Bug Fixes

* run rebuild dry run off the events queue ([#3505](https://github.com/engram-app/Engram/issues/3505)) ([6a5205f](https://github.com/engram-app/Engram/commit/6a5205f585905bbb36caba67a04aa00a324b6a39))

## [0.140.1](https://github.com/engram-app/Engram/compare/0.140.0...0.140.1) (2027-01-01)


### Bug Fixes

* convert a note's doc when its type changes ([#3500](https://github.com/engram-app/Engram/issues/3500)) ([583f291](https://github.com/engram-app/Engram/commit/583f2912d8a61a66ccfead18c1806ba15d40781c))

## [0.140.0](https://github.com/engram-app/Engram/compare/0.139.1...0.140.0) (2026-12-31)


### Features

* show users what got access to their notes ([#3484](https://github.com/engram-app/Engram/issues/3484)) ([46645a0](https://github.com/engram-app/Engram/commit/46645a061ed8053cdc59d3d46e616e87023434c0))
* stop storing note text twice (off) ([#3489](https://github.com/engram-app/Engram/issues/3489)) ([bd33067](https://github.com/engram-app/Engram/commit/bd33067d847b555ee1ed08a3069336d3a0fd51db))


### Bug Fixes

* check folder contents by vault ([#3496](https://github.com/engram-app/Engram/issues/3496)) ([ea0db21](https://github.com/engram-app/Engram/commit/ea0db212a3d21f7995d420a11c0ad53ffe17f1c6))
* keep text of a canvas renamed to .md ([#3491](https://github.com/engram-app/Engram/issues/3491)) ([76f93de](https://github.com/engram-app/Engram/commit/76f93deed8144da88d2685110973dfb946b75eb0))
* **mcp:** explain chat files sent without links ([#3494](https://github.com/engram-app/Engram/issues/3494)) ([c1771d2](https://github.com/engram-app/Engram/commit/c1771d28cc1ab2778367217c94515004093d1dce))
* probe each folder once for its contents ([#3499](https://github.com/engram-app/Engram/issues/3499)) ([6a92919](https://github.com/engram-app/Engram/commit/6a92919b87f0d3a66448964c6f187237417d96a8))
* refund the daily job's embed charges ([#3493](https://github.com/engram-app/Engram/issues/3493)) ([1bd1284](https://github.com/engram-app/Engram/commit/1bd1284caa3442d77eb12b8de9c6a9e0aceea4b5))

## [0.139.1](https://github.com/engram-app/Engram/compare/0.139.0...0.139.1) (2026-12-31)


### Bug Fixes

* audit explains a canvas never stored ([#3485](https://github.com/engram-app/Engram/issues/3485)) ([cc21ea3](https://github.com/engram-app/Engram/commit/cc21ea30bcd1f36105d31f4dafac4b7a76af2dff))
* feed no longer sends unsaved boards as empty ([#3488](https://github.com/engram-app/Engram/issues/3488)) ([6e8ac95](https://github.com/engram-app/Engram/commit/6e8ac95a224aa1019f7d2751744d14adfaebe451))

## [0.139.0](https://github.com/engram-app/Engram/compare/0.138.0...0.139.0) (2026-12-30)


### Features

* delete forever and empty trash ([#3476](https://github.com/engram-app/Engram/issues/3476)) ([bdf35a7](https://github.com/engram-app/Engram/commit/bdf35a7197194811e95832cc396ba7f81632c4d2))
* publish all eight skills ([#3445](https://github.com/engram-app/Engram/issues/3445)) ([311bdeb](https://github.com/engram-app/Engram/commit/311bdeb0b4eda1d697e36ea1e0138763f1593c05))


### Bug Fixes

* a lost key is never an empty read ([#3473](https://github.com/engram-app/Engram/issues/3473)) ([c0fb004](https://github.com/engram-app/Engram/commit/c0fb0049282f08847f00059e15efacf5d55fc740))
* keep links to a note whose folder moved ([#3474](https://github.com/engram-app/Engram/issues/3474)) ([7355fa3](https://github.com/engram-app/Engram/commit/7355fa33a6c78b349cc68edd323c9d256a34adaf))
* refuse a save meant for another note ([#3483](https://github.com/engram-app/Engram/issues/3483)) ([29af458](https://github.com/engram-app/Engram/commit/29af458f2574789d72162db9e4b802611deca972))
* **release:** ready the 16-bit vector delete ([#3479](https://github.com/engram-app/Engram/issues/3479)) ([8f7b621](https://github.com/engram-app/Engram/commit/8f7b621099aa9a998a3f531d2070ed24ea58617a))
* stop doubling waiting edits on a save ([#3480](https://github.com/engram-app/Engram/issues/3480)) ([c03fc8a](https://github.com/engram-app/Engram/commit/c03fc8a80e1dc3cc058ff777b68171b1f648b37b))

## [0.138.0](https://github.com/engram-app/Engram/compare/0.137.0...0.138.0) (2026-12-29)


### Features

* **i18n:** translate new web-app and email strings ([#3468](https://github.com/engram-app/Engram/issues/3468)) ([97b9f21](https://github.com/engram-app/Engram/commit/97b9f2189bd4edc550867115aba65cb171294f7d))


### Bug Fixes

* keep links apart on a reused path ([#3463](https://github.com/engram-app/Engram/issues/3463)) ([e7b39e4](https://github.com/engram-app/Engram/commit/e7b39e45f08a5736db53a0f0c9b35c1b31528542))
* name the plan limit that refused a request ([#3461](https://github.com/engram-app/Engram/issues/3461)) ([faad9bd](https://github.com/engram-app/Engram/commit/faad9bd153a14b2f77b00fd8714546346af142f8))
* no "deleted" while the key is down ([#3465](https://github.com/engram-app/Engram/issues/3465)) ([f18cffd](https://github.com/engram-app/Engram/commit/f18cffd43191fa6797f511261e15bc5e9bcfeaa1)), refs [#3459](https://github.com/engram-app/Engram/issues/3459)
* recheck files a restore left on an old version ([#3462](https://github.com/engram-app/Engram/issues/3462)) ([c054e78](https://github.com/engram-app/Engram/commit/c054e789796de29fcf92e762098cc181573be1a4))
* tell users and AI apps what happened ([#3467](https://github.com/engram-app/Engram/issues/3467)) ([faf8e4d](https://github.com/engram-app/Engram/commit/faf8e4d624465416e5f5c7dae5db70cc942d0df0))


### Performance Improvements

* read the note count alone from usage ([#3475](https://github.com/engram-app/Engram/issues/3475)) ([aabb2a0](https://github.com/engram-app/Engram/commit/aabb2a0eb07dd642f916614da935b992af90ea6c)), refs [#3448](https://github.com/engram-app/Engram/issues/3448)

## [0.137.0](https://github.com/engram-app/Engram/compare/0.136.0...0.137.0) (2026-12-29)


### Features

* check 4-bit search on large accounts ([#3454](https://github.com/engram-app/Engram/issues/3454)) ([2077ce5](https://github.com/engram-app/Engram/commit/2077ce5845a6b6c07a6e0366733b6ac4e4d36924))


### Bug Fixes

* keep a KMS stall out of transactions ([#3458](https://github.com/engram-app/Engram/issues/3458)) ([a43e59d](https://github.com/engram-app/Engram/commit/a43e59db1f77d17270ab05e40aba44916cfee6b3))
* move a folder into its same-named parent ([#3452](https://github.com/engram-app/Engram/issues/3452)) ([feae076](https://github.com/engram-app/Engram/commit/feae0765eced6553053f3305590d8146772af55e))
* pin a restored file to its new version ([#3450](https://github.com/engram-app/Engram/issues/3450)) ([cf3d8bb](https://github.com/engram-app/Engram/commit/cf3d8bb703c39b202b7b7dcefbb5315acf14920f))
* update property links after a rename ([#3449](https://github.com/engram-app/Engram/issues/3449)) ([d8e5907](https://github.com/engram-app/Engram/commit/d8e5907f60727f84b28a9ccaec6d11893b9753aa))

## [0.136.0](https://github.com/engram-app/Engram/compare/0.135.0...0.136.0) (2026-12-29)


### Features

* MCP access tokens live 90 minutes ([#3451](https://github.com/engram-app/Engram/issues/3451)) ([49f2f22](https://github.com/engram-app/Engram/commit/49f2f222b14a1e97a1f978eb1104dd98acdce43a))

## [0.135.0](https://github.com/engram-app/Engram/compare/0.134.0...0.135.0) (2026-12-29)


### Features

* serve the Muse domain challenge file ([#3444](https://github.com/engram-app/Engram/issues/3444)) ([5e819f0](https://github.com/engram-app/Engram/commit/5e819f095dd7ec5dccab01935b984f3ee2eb90f8))


### Bug Fixes

* retry a KMS blip on a user's first write ([#3439](https://github.com/engram-app/Engram/issues/3439)) ([3115395](https://github.com/engram-app/Engram/commit/3115395f543ce40241d297da3fe2ca3ad7f03a48))

## [0.134.0](https://github.com/engram-app/Engram/compare/0.133.0...0.134.0) (2026-12-28)


### Features

* add a Trash page to the web app ([#3426](https://github.com/engram-app/Engram/issues/3426)) ([b1cd025](https://github.com/engram-app/Engram/commit/b1cd025e5a77dfd340da4d61550e5c318dab9289))
* direct uploads can refuse a stale base ([#3425](https://github.com/engram-app/Engram/issues/3425)) ([253855c](https://github.com/engram-app/Engram/commit/253855c347d34be3c92776fe434a78c403c0d8fa))
* **i18n:** translate new web-app and email strings ([#3419](https://github.com/engram-app/Engram/issues/3419)) ([6c97bf1](https://github.com/engram-app/Engram/commit/6c97bf1dededdae5ba10afd474892d7deaf83e30))
* **i18n:** translate new web-app and email strings ([#3427](https://github.com/engram-app/Engram/issues/3427)) ([a78b6d9](https://github.com/engram-app/Engram/commit/a78b6d92a3bd7c511ef659d0268ada3110c13175))
* **i18n:** translate new web-app and email strings ([#3430](https://github.com/engram-app/Engram/issues/3430)) ([07af5c9](https://github.com/engram-app/Engram/commit/07af5c90b6490cc02a6c9242388fed8196788c4f))
* index note name per vault ([#3416](https://github.com/engram-app/Engram/issues/3416)) ([39a016c](https://github.com/engram-app/Engram/commit/39a016ca6e5b8fe28fe12c57b2e84ea098f1cceb))
* log why a refresh token reuse was a kill ([#3436](https://github.com/engram-app/Engram/issues/3436)) ([34d2c5b](https://github.com/engram-app/Engram/commit/34d2c5b7a7b1fa283f3ac5b6662387cdf26a1241)), refs [#2299](https://github.com/engram-app/Engram/issues/2299)


### Bug Fixes

* block deleted Clerk ids, email on new access ([#3428](https://github.com/engram-app/Engram/issues/3428)) ([4aa2ffb](https://github.com/engram-app/Engram/commit/4aa2ffb684d9ac6a8bc4312bdca3585159e6dfbd))
* departed-user cleanup, refunds and /pay ([#3421](https://github.com/engram-app/Engram/issues/3421)) ([c0d400c](https://github.com/engram-app/Engram/commit/c0d400c1a734bcec5feddc3e5b731943cce069f0))
* give approved device links time to finish ([#3420](https://github.com/engram-app/Engram/issues/3420)) ([bf79d8c](https://github.com/engram-app/Engram/commit/bf79d8cbbbbcf4df69217b8e4b3504ea5778b4a5))
* keep large socket frames in the JSON NIF ([#3441](https://github.com/engram-app/Engram/issues/3441)) ([7b1030c](https://github.com/engram-app/Engram/commit/7b1030c40709db4302ad60ea246bab658366bd7b))
* restore during a key outage, raw YAML rename ([#3431](https://github.com/engram-app/Engram/issues/3431)) ([49c498c](https://github.com/engram-app/Engram/commit/49c498c1e4e3648842db8a72e6a4fc01e962dbd6))
* send a canvas board the feed sent as empty ([#3434](https://github.com/engram-app/Engram/issues/3434)) ([7ea5d95](https://github.com/engram-app/Engram/commit/7ea5d95319318ef9bfa624a74145fde5f5c929e2))
* show limits, send welcome, clean first sync ([#3422](https://github.com/engram-app/Engram/issues/3422)) ([1a2dad3](https://github.com/engram-app/Engram/commit/1a2dad3003ff3b0ba276d22aef052725f50a0832))
* sign-in and device-link follow-ups ([#3432](https://github.com/engram-app/Engram/issues/3432)) ([058b9c3](https://github.com/engram-app/Engram/commit/058b9c3c9b30810e78a45001a0b15f6cabae352d))
* system parks never spend the user's bucket ([#3437](https://github.com/engram-app/Engram/issues/3437)) ([7df5154](https://github.com/engram-app/Engram/commit/7df5154aa2bb7ad28ae65c02747451ff02f731e7))
* update canvas links after a rename ([#3438](https://github.com/engram-app/Engram/issues/3438)) ([7860b70](https://github.com/engram-app/Engram/commit/7860b70cd52906f071fd19c0817594e9e32b6223))
* **web:** keep unsent notes when refused ([#3435](https://github.com/engram-app/Engram/issues/3435)) ([4d8bf7b](https://github.com/engram-app/Engram/commit/4d8bf7bf249a4f5b7e4b33dace0541646c4434aa))
* **web:** property edit clears the raw YAML ([#3429](https://github.com/engram-app/Engram/issues/3429)) ([de5aae7](https://github.com/engram-app/Engram/commit/de5aae7a5fc28c1683b890ed0c397acdef3729f4))


### Performance Improvements

* JSON and S3 XML in Rust, one JSON module ([#3423](https://github.com/engram-app/Engram/issues/3423)) ([2c67c79](https://github.com/engram-app/Engram/commit/2c67c7981449a39dc6d05a1245b42bb3597fc3c3))

## [0.133.0](https://github.com/engram-app/Engram/compare/0.132.0...0.133.0) (2026-12-28)


### Features

* **mcp:** setup_index tool for a folder's index ([#3412](https://github.com/engram-app/Engram/issues/3412)) ([6a45c95](https://github.com/engram-app/Engram/commit/6a45c9589cfe388f776f0e64d56a8a02ba37bad4))


### Bug Fixes

* decode large request bodies in Rust ([#3413](https://github.com/engram-app/Engram/issues/3413)) ([bd6636a](https://github.com/engram-app/Engram/commit/bd6636a3c29530d5ac2934f2b4a1135d66c850c7))

## [0.132.0](https://github.com/engram-app/Engram/compare/0.131.2...0.132.0) (2026-12-28)


### Features

* old-plugin email waits 3 days, 90-day cap ([#3407](https://github.com/engram-app/Engram/issues/3407)) ([50fb31e](https://github.com/engram-app/Engram/commit/50fb31ea4b100664647576adede9c9bd5cf45319))


### Bug Fixes

* **mcp:** tell AI when an index has the wrong name ([#3408](https://github.com/engram-app/Engram/issues/3408)) ([250e3e2](https://github.com/engram-app/Engram/commit/250e3e2450285ba927ab77474f259b7cc7a3a493))
* **mcp:** three replies that misled AI clients ([#3406](https://github.com/engram-app/Engram/issues/3406)) ([19b8c43](https://github.com/engram-app/Engram/commit/19b8c435550250bd420302e429b5acf05d202ad2))

## [0.131.2](https://github.com/engram-app/Engram/compare/0.131.1...0.131.2) (2026-12-28)


### Bug Fixes

* daily re-index never charges users ([#3403](https://github.com/engram-app/Engram/issues/3403)) ([5359afe](https://github.com/engram-app/Engram/commit/5359afe0874bfe4250a4d65be181bada50b36d48))

## [0.131.1](https://github.com/engram-app/Engram/compare/0.131.0...0.131.1) (2026-12-27)


### Bug Fixes

* **attachments:** busy answer when seals stall ([#3400](https://github.com/engram-app/Engram/issues/3400)) ([3a22716](https://github.com/engram-app/Engram/commit/3a227161ae2731b75d0883ae691f5cbbdd93d139))
* audit explains quotes lost in lists and maps ([#3398](https://github.com/engram-app/Engram/issues/3398)) ([66b5388](https://github.com/engram-app/Engram/commit/66b5388c60fe0f56469be60a4d3dadd945656c72))
* keep numbers in properties as typed ([#3396](https://github.com/engram-app/Engram/issues/3396)) ([dd338a3](https://github.com/engram-app/Engram/commit/dd338a340be38167706b7f6cddff8f0e1cb1376c))
* read one folder, not the vault, in listings ([#3401](https://github.com/engram-app/Engram/issues/3401)) ([02a4ffa](https://github.com/engram-app/Engram/commit/02a4ffa049a0e43d64656de653f2ba82471d6a8e))

## [0.131.0](https://github.com/engram-app/Engram/compare/0.130.1...0.131.0) (2026-12-27)


### Features

* change properties on many notes, flag off ([#3384](https://github.com/engram-app/Engram/issues/3384)) ([248b98f](https://github.com/engram-app/Engram/commit/248b98f2ec892502127b864b7776447c81fb7092))
* email users stuck on an old plugin ([#3374](https://github.com/engram-app/Engram/issues/3374)) ([8306de8](https://github.com/engram-app/Engram/commit/8306de845a7072b60306d52e45134515cfc623d7))
* faster push checks, dialyzer after push ([#3375](https://github.com/engram-app/Engram/issues/3375)) ([56e7e21](https://github.com/engram-app/Engram/commit/56e7e2168b139b3edc7780a4d7975833bb7f9e5e))
* folder index in MCP replies, flag off ([#3379](https://github.com/engram-app/Engram/issues/3379)) ([cf49d8d](https://github.com/engram-app/Engram/commit/cf49d8d3d49b5ff513f7fc637ec7483f15c7cbe3))
* folder overview and new-property notes for AI ([#3381](https://github.com/engram-app/Engram/issues/3381)) ([69a3c1b](https://github.com/engram-app/Engram/commit/69a3c1b6475af9bfd58e29afeb235c5d8a4509b2))
* properties in search results, missing filter ([#3383](https://github.com/engram-app/Engram/issues/3383)) ([7c5d405](https://github.com/engram-app/Engram/commit/7c5d405bb11896d0c7b765309ea8b0e3a337d9fd))
* skills to make and bring in your own skills ([#3391](https://github.com/engram-app/Engram/issues/3391)) ([fe6fd34](https://github.com/engram-app/Engram/commit/fe6fd34be12c79aa93c1a381a17e283eea8ab22d))
* skills to organize, tidy and template notes ([#3387](https://github.com/engram-app/Engram/issues/3387)) ([09c498f](https://github.com/engram-app/Engram/commit/09c498fc62c8254d62c05582304e384299dc525a))


### Bug Fixes

* **auth:** log if a signed-out plugin has the fix ([#3377](https://github.com/engram-app/Engram/issues/3377)) ([4d58bb0](https://github.com/engram-app/Engram/commit/4d58bb0fe26d4114c38de2ee4e5aedd7bfe3fb90))
* keep punctuation out of i18n URL checks ([#3388](https://github.com/engram-app/Engram/issues/3388)) ([2ce344a](https://github.com/engram-app/Engram/commit/2ce344a21ada4e7a922adac62205fe7656de9aa6))
* keep renames newer than the saved index ([#3378](https://github.com/engram-app/Engram/issues/3378)) ([6667708](https://github.com/engram-app/Engram/commit/666770825177623d25874cb43de8a34ce664bf29))

## [0.130.1](https://github.com/engram-app/Engram/compare/0.130.0...0.130.1) (2026-12-26)


### Bug Fixes

* **index:** let a rebuild with parked notes finish ([#3370](https://github.com/engram-app/Engram/issues/3370)) ([99cdd02](https://github.com/engram-app/Engram/commit/99cdd024859438e63121d7ba4d675c6bf2f74a46))

## [0.130.0](https://github.com/engram-app/Engram/compare/0.129.0...0.130.0) (2026-12-25)


### Features

* compare 4-bit and 16-bit search live ([#3357](https://github.com/engram-app/Engram/issues/3357)) ([aa6e98d](https://github.com/engram-app/Engram/commit/aa6e98dce74753a4be5cfda6811a3a43e71b3e8f))
* **crypto:** resume a key rotation that stopped ([#3340](https://github.com/engram-app/Engram/issues/3340)) ([9cc4907](https://github.com/engram-app/Engram/commit/9cc49075d194f67ec8cb759d9c53deae00984978))
* **i18n:** translate new web-app and email strings ([#3341](https://github.com/engram-app/Engram/issues/3341)) ([673508f](https://github.com/engram-app/Engram/commit/673508f27b550d6ba1139b95b16684532cb7c7c8))
* **mcp:** add search and fetch for ChatGPT ([#3356](https://github.com/engram-app/Engram/issues/3356)) ([8a2958d](https://github.com/engram-app/Engram/commit/8a2958d1d3b081f30b98b73b9b0167ac7275a76d))
* **mcp:** ChatGPT @ picker, account label ([#3368](https://github.com/engram-app/Engram/issues/3368)) ([fa2fcd2](https://github.com/engram-app/Engram/commit/fa2fcd23628544282d7a8e9697c889e60d1f9b0d))
* **mcp:** ship Engram skills to ChatGPT, Claude ([#3365](https://github.com/engram-app/Engram/issues/3365)) ([2b798b4](https://github.com/engram-app/Engram/commit/2b798b463924cd38dc82c6777d2651bcf0227c3d))
* **mcp:** show the picture in read_notes ([#3360](https://github.com/engram-app/Engram/issues/3360)) ([5331e48](https://github.com/engram-app/Engram/commit/5331e489e8670cf9cd6030a376dec5de3b20871b))
* re-seal old attachments as format 2 ([#3358](https://github.com/engram-app/Engram/issues/3358)) ([77adddd](https://github.com/engram-app/Engram/commit/77adddd7b369e02e885f0ab2911559c7f4cd5e2a))
* run CI's fast checks on commit and push ([#3361](https://github.com/engram-app/Engram/issues/3361)) ([c87c18b](https://github.com/engram-app/Engram/commit/c87c18b6fa87e294f40b00177ea91d0f39b93415))
* sync MCP tool docs to marketing on merge ([#3353](https://github.com/engram-app/Engram/issues/3353)) ([9f03ab4](https://github.com/engram-app/Engram/commit/9f03ab4efd915cff51304f0b81a0bca29171d09f))


### Bug Fixes

* **attachments:** re-seal operators' files first ([#3364](https://github.com/engram-app/Engram/issues/3364)) ([337ea47](https://github.com/engram-app/Engram/commit/337ea47bacba7f33cb44ed9cc05f76d81b24abc8)), refs [#3358](https://github.com/engram-app/Engram/issues/3358)
* **attachments:** undo holds the re-seal ledger ([#3366](https://github.com/engram-app/Engram/issues/3366)) ([07ee5bb](https://github.com/engram-app/Engram/commit/07ee5bb2894ab304605f51e64bc266c364027499)), refs [#3358](https://github.com/engram-app/Engram/issues/3358)
* keep 512 numbers in the 4-bit vector ([#3346](https://github.com/engram-app/Engram/issues/3346)) ([6b49799](https://github.com/engram-app/Engram/commit/6b49799aa79e08b3d17885f050b3dfe14d72dc91))
* keep link tokens out of server logs ([#3345](https://github.com/engram-app/Engram/issues/3345)) ([bbb19e1](https://github.com/engram-app/Engram/commit/bbb19e1861de79235f557d426ccd396846f7471b))
* **sync:** keep a note's live edits in order ([#3351](https://github.com/engram-app/Engram/issues/3351)) ([65921b2](https://github.com/engram-app/Engram/commit/65921b2a96567a27cc213c1537eab5b5f098bdb8))
* **web:** renew the login token on every socket ([#3369](https://github.com/engram-app/Engram/issues/3369)) ([855db45](https://github.com/engram-app/Engram/commit/855db45ea6c4c730e6832bf8e4762e700e07b80f))
* **web:** wipe the last user's notes on load ([#3354](https://github.com/engram-app/Engram/issues/3354)) ([f098d68](https://github.com/engram-app/Engram/commit/f098d684fee3889f8823e998cb30930da7da2c15))

## [0.129.0](https://github.com/engram-app/Engram/compare/0.128.0...0.129.0) (2026-12-25)


### Features

* AI-tool files go straight to and from S3 ([#3331](https://github.com/engram-app/Engram/issues/3331)) ([645f17e](https://github.com/engram-app/Engram/commit/645f17e92bc2a8ad2c1edd2a52317e9e9863b295))
* announce the 2026-12-24 privacy policy ([#3343](https://github.com/engram-app/Engram/issues/3343)) ([69e934b](https://github.com/engram-app/Engram/commit/69e934bf9328ac18fd660c197c35802b02c50835))
* explain an export before it starts ([#3330](https://github.com/engram-app/Engram/issues/3330)) ([89452c1](https://github.com/engram-app/Engram/commit/89452c1e60cdb78cd74a3d555d33f66d5d3ed4ba))
* leave out Qdrant points without a vector ([#3332](https://github.com/engram-app/Engram/issues/3332)) ([cb5e6a6](https://github.com/engram-app/Engram/commit/cb5e6a618a35a2ec07e90a0be7fbf37c9250c786))


### Bug Fixes

* count tool folders a page at a time ([#3337](https://github.com/engram-app/Engram/issues/3337)) ([3a99db8](https://github.com/engram-app/Engram/commit/3a99db89a6a495af531e8acc21734a20e11ae6ea))
* **mcp:** page a read of more than 20 notes ([#3336](https://github.com/engram-app/Engram/issues/3336)) ([62bee88](https://github.com/engram-app/Engram/commit/62bee88d6a2b7d42b98f38a821efc2062a3a2de6))
* queue files saved while a purge runs ([#3339](https://github.com/engram-app/Engram/issues/3339)) ([d6eaaac](https://github.com/engram-app/Engram/commit/d6eaaac504f871e874f469ff93bd6e7eefc0b513))
* read one vault for the top of the file tree ([#3344](https://github.com/engram-app/Engram/issues/3344)) ([e1ab43b](https://github.com/engram-app/Engram/commit/e1ab43b8728a95d6ef78a37f8bed1c868a130aa8))
* tell devices when a vault is deleted ([#3334](https://github.com/engram-app/Engram/issues/3334)) ([3b01960](https://github.com/engram-app/Engram/commit/3b019609af57a3d36807ad2bc9d165d2a06eab34))
* **web:** stop losing unsent text ([#3338](https://github.com/engram-app/Engram/issues/3338)) ([2ef1fed](https://github.com/engram-app/Engram/commit/2ef1fed337e512e9a304ac8e1866a2e79bd3cf18))


### Performance Improvements

* hold version walk while rebuilds queue ([#3342](https://github.com/engram-app/Engram/issues/3342)) ([5a6732f](https://github.com/engram-app/Engram/commit/5a6732f10f4baf0544313e5aac542cb65f895e46))

## [0.128.0](https://github.com/engram-app/Engram/compare/0.127.1...0.128.0) (2026-12-24)


### Features

* account export in Settings ([#3313](https://github.com/engram-app/Engram/issues/3313)) ([2c04692](https://github.com/engram-app/Engram/commit/2c0469259a062017d7d0b1d18400b7a9e9297b1b))
* **i18n:** translate new web-app and email strings ([#3310](https://github.com/engram-app/Engram/issues/3310)) ([b1c9af2](https://github.com/engram-app/Engram/commit/b1c9af2755f0a567d15e02343d0878c8068500b0))
* **i18n:** translate new web-app and email strings ([#3321](https://github.com/engram-app/Engram/issues/3321)) ([a37b420](https://github.com/engram-app/Engram/commit/a37b4206cd8fdbb9862d6042b8824b0ead569c9a))
* **i18n:** translate new web-app and email strings ([#3326](https://github.com/engram-app/Engram/issues/3326)) ([8ecc891](https://github.com/engram-app/Engram/commit/8ecc8912e0b0618643615266a2540eaa884dba48))
* keep the vault tree in the browser ([#3328](https://github.com/engram-app/Engram/issues/3328)) ([02c239c](https://github.com/engram-app/Engram/commit/02c239c9339bcb06c763a9aae7b575cd01f5a604))
* limit every folder in a vault by plan ([#3314](https://github.com/engram-app/Engram/issues/3314)) ([83e2e8d](https://github.com/engram-app/Engram/commit/83e2e8db4eeb031a56cab3eb87498b49ef26a775))
* purge trash with one job per owner ([#3316](https://github.com/engram-app/Engram/issues/3316)) ([8fea376](https://github.com/engram-app/Engram/commit/8fea376b3d6289f439e11297a2a7384819e84760))
* read the vault tree in pages ([#3319](https://github.com/engram-app/Engram/issues/3319)) ([62a324e](https://github.com/engram-app/Engram/commit/62a324e460dba91e8bc112b677eda5190e06827e))


### Bug Fixes

* log why jobs and requests are refused ([#3323](https://github.com/engram-app/Engram/issues/3323)) ([88e528b](https://github.com/engram-app/Engram/commit/88e528ba79f2c4b9677fd94c68930aedd32feecd))
* mark account export endpoints internal ([#3327](https://github.com/engram-app/Engram/issues/3327)) ([d192222](https://github.com/engram-app/Engram/commit/d192222096dc830f9f7e33a96951e0568a2b7b72))
* recheck duplicate paths after the hour ([#3315](https://github.com/engram-app/Engram/issues/3315)) ([44230aa](https://github.com/engram-app/Engram/commit/44230aab5461482ad314c2339c747d06980523ea))


### Performance Improvements

* store the vault tree a page at a time ([#3329](https://github.com/engram-app/Engram/issues/3329)) ([85d0e13](https://github.com/engram-app/Engram/commit/85d0e132da044e9f3b4800088642aeb582ba5f7c))

## [0.127.1](https://github.com/engram-app/Engram/compare/0.127.0...0.127.1) (2026-12-24)


### Bug Fixes

* keep settings open under a Clerk prompt ([#3311](https://github.com/engram-app/Engram/issues/3311)) ([ef9c90e](https://github.com/engram-app/Engram/commit/ef9c90ea36b64c5a710a62e4e99cf54a36f758f4))
* keep the retention promises we publish ([#3309](https://github.com/engram-app/Engram/issues/3309)) ([ee78c67](https://github.com/engram-app/Engram/commit/ee78c67010db62a2e137ec8050300f1024c217ba))
* list sessions from every device ([#3308](https://github.com/engram-app/Engram/issues/3308)) ([83988a8](https://github.com/engram-app/Engram/commit/83988a8f00b2f1e53df9b56d5ea4f0545b7ffb40))


### Performance Improvements

* read vault folders once, cap empty ones ([#3306](https://github.com/engram-app/Engram/issues/3306)) ([6c7916a](https://github.com/engram-app/Engram/commit/6c7916a98e4f033cd8c2575402b564f73fc33031))

## [0.127.0](https://github.com/engram-app/Engram/compare/0.126.0...0.127.0) (2026-12-24)


### Features

* 4-bit search vectors, off by default ([#3292](https://github.com/engram-app/Engram/issues/3292)) ([61cc9a2](https://github.com/engram-app/Engram/commit/61cc9a228df8a7b546d640012ad91fc126d2ef34))
* **mcp:** 15 tools, paged reads, less context ([#3285](https://github.com/engram-app/Engram/issues/3285)) ([bb39c88](https://github.com/engram-app/Engram/commit/bb39c8853b3da3d63f995ad7b316a7ca8b69a31d))
* **mcp:** connector metadata for AI app directories ([#3301](https://github.com/engram-app/Engram/issues/3301)) ([bd62a78](https://github.com/engram-app/Engram/commit/bd62a78aa8986a3baef6195ad4795f9df3705e6e))
* **mcp:** keep replaced tools listed for ChatGPT ([#3303](https://github.com/engram-app/Engram/issues/3303)) ([33b8770](https://github.com/engram-app/Engram/commit/33b8770d3f55c6c02494731e7b96cca6d0dbdfe1))


### Bug Fixes

* add the 4-bit vector within prod's limit ([#3300](https://github.com/engram-app/Engram/issues/3300)) ([e9ffca7](https://github.com/engram-app/Engram/commit/e9ffca7d9d823e8bb4339f9a73f92be1d2108e98))
* keyword results when the vector store is down ([#3291](https://github.com/engram-app/Engram/issues/3291)) ([ff7f210](https://github.com/engram-app/Engram/commit/ff7f210bfd641e2ced2051a766cb0be877c4a98d))
* look deeper for quoted phrases ([#3293](https://github.com/engram-app/Engram/issues/3293)) ([2801e05](https://github.com/engram-app/Engram/commit/2801e057c57804d5be0d8328dcf81970499146af))
* **mcp:** keep replies under the client cutoff ([#3297](https://github.com/engram-app/Engram/issues/3297)) ([fd077d8](https://github.com/engram-app/Engram/commit/fd077d8a5b86e1eb7aeb9bff0c0bd42657d52d48))
* **mcp:** keep the extension in rename_note ([#3295](https://github.com/engram-app/Engram/issues/3295)) ([903e72b](https://github.com/engram-app/Engram/commit/903e72b725aa2a8336015c0a8aa3aecc57b4548e))


### Performance Improvements

* vault tree reads its folder rows once ([#3302](https://github.com/engram-app/Engram/issues/3302)) ([ee49c9a](https://github.com/engram-app/Engram/commit/ee49c9a893b5163407d64f5d05e53691cb6eccf3))

## [0.126.0](https://github.com/engram-app/Engram/compare/0.125.0...0.126.0) (2026-12-23)


### Features

* count parallel refreshes of one sign-in ([#3271](https://github.com/engram-app/Engram/issues/3271)) ([94dc13b](https://github.com/engram-app/Engram/commit/94dc13b8fa86f1f540ab780b70ee1239d18f67c9))
* heal notes at two index paths, off ([#3261](https://github.com/engram-app/Engram/issues/3261)) ([dc5fdc3](https://github.com/engram-app/Engram/commit/dc5fdc362d33bc6c9cb093816959f8b1979c52d9))
* **i18n:** translate new web-app and email strings ([#3274](https://github.com/engram-app/Engram/issues/3274)) ([9ed9024](https://github.com/engram-app/Engram/commit/9ed9024531a050d67b67b156d309005c88d58d34))
* **mcp:** send get_notes text once by default ([#3284](https://github.com/engram-app/Engram/issues/3284)) ([96a1845](https://github.com/engram-app/Engram/commit/96a18456cce150a077ecf33112fbab873b3d696b))
* off-peak frontmatter normalize pass ([#3146](https://github.com/engram-app/Engram/issues/3146)) ([c12b7c5](https://github.com/engram-app/Engram/commit/c12b7c55822e8e4dc74343e5465aa1774348bd1d))
* unname display_ct, widen slice sum sweep ([#3134](https://github.com/engram-app/Engram/issues/3134)) ([48f847d](https://github.com/engram-app/Engram/commit/48f847d5def859fb0a29fba5db7d05c2ed260d75))
* **web:** empty upload box for agent uploads ([#3283](https://github.com/engram-app/Engram/issues/3283)) ([ee6a643](https://github.com/engram-app/Engram/commit/ee6a643c409579469d050faa4a7bcba550d9723e))


### Bug Fixes

* canvas heal skips contradicting copies ([#3228](https://github.com/engram-app/Engram/issues/3228)) ([981cdd1](https://github.com/engram-app/Engram/commit/981cdd1307ed06ab5c6203793209a6a34133575e))
* catch-up steps over an unreadable note ([#3256](https://github.com/engram-app/Engram/issues/3256)) ([c4f20aa](https://github.com/engram-app/Engram/commit/c4f20aa458168b34cded9190ded54fd15200437a))
* gen 2 feed failure never fails a note write ([#3130](https://github.com/engram-app/Engram/issues/3130)) ([0b2e112](https://github.com/engram-app/Engram/commit/0b2e112e353534beaed5a93a1d3f342eb0b431d2))
* **mcp:** keep get_notes valid for old clients ([#3289](https://github.com/engram-app/Engram/issues/3289)) ([e920260](https://github.com/engram-app/Engram/commit/e92026098975ca81af69327b2e4c908b01dd4219))
* **mcp:** match OpenAI's file input schema ([#3263](https://github.com/engram-app/Engram/issues/3263)) ([0646792](https://github.com/engram-app/Engram/commit/0646792513fd3d34e5850df33d0575d0b42f19f9))
* **mcp:** retry chat file imports safely ([#3281](https://github.com/engram-app/Engram/issues/3281)) ([aaac963](https://github.com/engram-app/Engram/commit/aaac963b9e89b582e483a445990afa57ee5db9bf))
* **release:** HOLD: floor to 0.125.0 ([#3248](https://github.com/engram-app/Engram/issues/3248)) ([d7f52d4](https://github.com/engram-app/Engram/commit/d7f52d4ea8b751c8a2753c5655691a388f79390e))
* **web:** keep new notes when saved list is lost ([#3258](https://github.com/engram-app/Engram/issues/3258)) ([d6847b5](https://github.com/engram-app/Engram/commit/d6847b5f722cbb1e01b5883c76911b7f258388b7))
* **web:** keep uploads in their vault ([#3264](https://github.com/engram-app/Engram/issues/3264)) ([6da4a84](https://github.com/engram-app/Engram/commit/6da4a84970af72dff479a8798907ab63ce5f5c20))


### Performance Improvements

* path lookup stops reading the whole vault ([#3241](https://github.com/engram-app/Engram/issues/3241)) ([a18cda6](https://github.com/engram-app/Engram/commit/a18cda676a1b586b66174773ef39b550ec62fe37))

## [0.125.0](https://github.com/engram-app/Engram/compare/0.124.0...0.125.0) (2026-12-23)


### Features

* **search:** run the last rework steps by flag ([#3247](https://github.com/engram-app/Engram/issues/3247)) ([97ef692](https://github.com/engram-app/Engram/commit/97ef692f7740cc0c0adb8dab965737a713838215))


### Bug Fixes

* answer a refresh whose reply was lost ([#3242](https://github.com/engram-app/Engram/issues/3242)) ([c9abbfc](https://github.com/engram-app/Engram/commit/c9abbfc9b68d5513204817dfcf9ec16f3328b064))
* keep a legacy row in one cipher format ([#3221](https://github.com/engram-app/Engram/issues/3221)) ([d1d0a9c](https://github.com/engram-app/Engram/commit/d1d0a9c0d454d9cebc179453df370735b47efc1d))
* keep properties a write-back left alone ([#3233](https://github.com/engram-app/Engram/issues/3233)) ([323daee](https://github.com/engram-app/Engram/commit/323daeeb1c5f195c2735af1eb254baf1b0e5868b))
* list attachment-only folders over MCP ([#3246](https://github.com/engram-app/Engram/issues/3246)) ([7bdae16](https://github.com/engram-app/Engram/commit/7bdae16a7b542c9fde8b81094bf62ea6c6527070))
* stop kwsearch cleanly on SIGTERM ([#3245](https://github.com/engram-app/Engram/issues/3245)) ([e4a49df](https://github.com/engram-app/Engram/commit/e4a49dfc12107bc67a4049c82b0b5ccc81c81b78))
* **web:** keep offline creates and deletes ([#3229](https://github.com/engram-app/Engram/issues/3229)) ([c787dca](https://github.com/engram-app/Engram/commit/c787dca57c60ba364e5c3b1056d935122eeecfe3))

## [0.124.0](https://github.com/engram-app/Engram/compare/0.123.0...0.124.0) (2026-12-22)


### Features

* count leftover properties in the audit ([#3178](https://github.com/engram-app/Engram/issues/3178)) ([6958c24](https://github.com/engram-app/Engram/commit/6958c2493c6720fdfb65c87166d393986494547d))


### Bug Fixes

* cap concurrent folder creates per user ([#3220](https://github.com/engram-app/Engram/issues/3220)) ([bcff786](https://github.com/engram-app/Engram/commit/bcff7867ca0e383b591d4a55617c3917a385caff))


### Performance Improvements

* one folder walk per page of notes ([#3224](https://github.com/engram-app/Engram/issues/3224)) ([41889af](https://github.com/engram-app/Engram/commit/41889aff6e59f9573186874f755f248285478235))
* T2a index contract (old indexes, key swaps) ([#3066](https://github.com/engram-app/Engram/issues/3066)) ([e3694e4](https://github.com/engram-app/Engram/commit/e3694e423232653464339bc47dd706d00a73ffc9))

## [0.123.0](https://github.com/engram-app/Engram/compare/0.122.0...0.123.0) (2026-12-22)


### Features

* add 2x chunk sizes behind a flag ([#3135](https://github.com/engram-app/Engram/issues/3135)) ([af66aa3](https://github.com/engram-app/Engram/commit/af66aa39c496475b29ceb5804b013da5bed22023))
* **release:** owner one-off for the C3 reindex ([#3147](https://github.com/engram-app/Engram/issues/3147)) ([d873185](https://github.com/engram-app/Engram/commit/d873185634eb47745ed486acd05117cde5706968))


### Bug Fixes

* close the body audit's pass gaps ([#3168](https://github.com/engram-app/Engram/issues/3168)) ([efb9a65](https://github.com/engram-app/Engram/commit/efb9a65d1520aee89fd87d0a2fe43ffb5a80ac93))
* **db:** source id on link basename index ([#3144](https://github.com/engram-app/Engram/issues/3144)) ([043c7fc](https://github.com/engram-app/Engram/commit/043c7fc779fb4080bdc7baed068bf0e5c0ce6724))
* drop index of a note trashed mid-job ([#3203](https://github.com/engram-app/Engram/issues/3203)) ([b3c9865](https://github.com/engram-app/Engram/commit/b3c9865587f2caf2a6cd1c3b7d7af1de40a89b03))
* empty folders after the marker stop ([#3215](https://github.com/engram-app/Engram/issues/3215)) ([a2a007e](https://github.com/engram-app/Engram/commit/a2a007e1533a5610797da4cfa7e0701507b89b9f))
* refuse key rotation unless switched on ([#3217](https://github.com/engram-app/Engram/issues/3217)) ([eaf3bd1](https://github.com/engram-app/Engram/commit/eaf3bd1cd45184e4e62c6ab676f4675f314a9beb))
* revoke app role CREATE on schema public ([#3148](https://github.com/engram-app/Engram/issues/3148)) ([cc3a1fb](https://github.com/engram-app/Engram/commit/cc3a1fbbed07b38bd8c1a5163df78c6469bb5383))

## [0.122.0](https://github.com/engram-app/Engram/compare/0.121.0...0.122.0) (2026-12-22)


### Features

* **i18n:** translate new web-app and email strings ([#3181](https://github.com/engram-app/Engram/issues/3181)) ([0b0e3e4](https://github.com/engram-app/Engram/commit/0b0e3e4984b962535128e15aaab6cf4e7a63064b))
* **i18n:** translate new web-app and email strings ([#3200](https://github.com/engram-app/Engram/issues/3200)) ([1c85354](https://github.com/engram-app/Engram/commit/1c85354d97a77f12ccda8208ec69fd1bfcb75d98))
* keyword write stop for the vector store ([#3156](https://github.com/engram-app/Engram/issues/3156)) ([cdae2e8](https://github.com/engram-app/Engram/commit/cdae2e82da306b9315466e3c7577ed2d61dcbc58))
* redesign upload page and chat box ([#3197](https://github.com/engram-app/Engram/issues/3197)) ([63009c0](https://github.com/engram-app/Engram/commit/63009c0596bca18ed05edfca242facc983052090))


### Bug Fixes

* account-deleted mail job, bounded sweep ([#3131](https://github.com/engram-app/Engram/issues/3131)) ([e6c9915](https://github.com/engram-app/Engram/commit/e6c991582560e0803c0f52b9bbd1e49b1ada5b2f))
* keep a drifted body before a save ([#3199](https://github.com/engram-app/Engram/issues/3199)) ([4220fb6](https://github.com/engram-app/Engram/commit/4220fb6382ac187cfb91838843ccb6d7e9a81cf7))
* keep AWS role credentials through an outage ([#3154](https://github.com/engram-app/Engram/issues/3154)) ([9070a7a](https://github.com/engram-app/Engram/commit/9070a7a5b61ca3646923856be33b5c890182684f))
* keep canvas cards the stored body holds ([#3187](https://github.com/engram-app/Engram/issues/3187)) ([aeefce6](https://github.com/engram-app/Engram/commit/aeefce6c06ded9a3b2458a884f5af8f5fc78fc7b))
* keep property text that starts indented ([#3163](https://github.com/engram-app/Engram/issues/3163)) ([826e800](https://github.com/engram-app/Engram/commit/826e80023664640bf4d9350d8de1b9f030e0557f))
* keyword repair converges, hybrid falls back ([#3157](https://github.com/engram-app/Engram/issues/3157)) ([65b2f6a](https://github.com/engram-app/Engram/commit/65b2f6ae6aa634642ec73e7580869794dfd17e30))
* make ChatGPT file import work ([#3161](https://github.com/engram-app/Engram/issues/3161)) ([4652181](https://github.com/engram-app/Engram/commit/46521817d96489685cdf6f7f0d6d842c066f9c6e))
* **notes:** read a keyless canvas as a canvas ([#3201](https://github.com/engram-app/Engram/issues/3201)) ([6c8cb07](https://github.com/engram-app/Engram/commit/6c8cb073f4079c5f292c1c6f27149785b839f98c))
* **notes:** read a note by id on its primary key ([#3185](https://github.com/engram-app/Engram/issues/3185)) ([4909aea](https://github.com/engram-app/Engram/commit/4909aea229a5574f40b9ccfc55ce2b0fe37aadb2))
* refuse note files as attachments ([#3174](https://github.com/engram-app/Engram/issues/3174)) ([162f277](https://github.com/engram-app/Engram/commit/162f277c4fefd4bac0b3289c5492f4b6a36db69b))
* sample room peak inside the backend ([#3173](https://github.com/engram-app/Engram/issues/3173)) ([3f25269](https://github.com/engram-app/Engram/commit/3f252696eb26a6014fcf3e3b7d5ef743160d2417))
* **web:** idle open note misses remote edits ([#3192](https://github.com/engram-app/Engram/issues/3192)) ([ec616c9](https://github.com/engram-app/Engram/commit/ec616c99b28188a5a338af9acd10cec098166ecf))

## [0.121.0](https://github.com/engram-app/Engram/compare/0.120.0...0.121.0) (2026-12-22)


### Features

* run the body drift audit by flag ([#3132](https://github.com/engram-app/Engram/issues/3132)) ([a15269e](https://github.com/engram-app/Engram/commit/a15269e02e8b9efa442e0a3d84c624d8e824c921))


### Bug Fixes

* keep boards only the stored body holds ([#3143](https://github.com/engram-app/Engram/issues/3143)) ([a15269e](https://github.com/engram-app/Engram/commit/a15269e02e8b9efa442e0a3d84c624d8e824c921))
* translate plurals that never passed checks ([#3153](https://github.com/engram-app/Engram/issues/3153)) ([a15269e](https://github.com/engram-app/Engram/commit/a15269e02e8b9efa442e0a3d84c624d8e824c921))

## [0.120.0](https://github.com/engram-app/Engram/compare/0.119.1...0.120.0) (2026-12-22)


### Features

* **web:** canonical frontmatter through wasm ([#3133](https://github.com/engram-app/Engram/issues/3133)) ([602c334](https://github.com/engram-app/Engram/commit/602c334f62c489971fedc83f94b9584701694e72))


### Bug Fixes

* chat import listing and widget logs ([#3126](https://github.com/engram-app/Engram/issues/3126)) ([7a3cd4b](https://github.com/engram-app/Engram/commit/7a3cd4bf5779d544effc2c8766556c51935e21e2))
* flags file accepts kwsearch gens and ranking knobs ([#3122](https://github.com/engram-app/Engram/issues/3122)) ([08483a0](https://github.com/engram-app/Engram/commit/08483a06447470fc0c3188879b3bdf509c90781e))
* keep every frontmatter key on save ([#3142](https://github.com/engram-app/Engram/issues/3142)) ([d31493f](https://github.com/engram-app/Engram/commit/d31493f15d52d2df01f6f037b8b7b5bd28761cdb))
* keep statement text out of role errors ([#3129](https://github.com/engram-app/Engram/issues/3129)) ([7b881ac](https://github.com/engram-app/Engram/commit/7b881ac68056db92d95d547d5d1cab6728f8745d))

## [0.119.1](https://github.com/engram-app/Engram/compare/0.119.0...0.119.1) (2026-12-22)


### Bug Fixes

* stop Vite dep scan skip in e2e dev server ([#3121](https://github.com/engram-app/Engram/issues/3121)) ([263a8a3](https://github.com/engram-app/Engram/commit/263a8a365aa16baf734e9eac22f23640b0c29dd7))

## [0.119.0](https://github.com/engram-app/Engram/compare/0.118.0...0.119.0) (2026-12-19)


### Features

* accept previous key for checkout binding ([#3104](https://github.com/engram-app/Engram/issues/3104)) ([8fc578a](https://github.com/engram-app/Engram/commit/8fc578af01db93e6f4cd61da0c87d5d95f101b0a))
* accept several Paddle webhook secrets ([#3099](https://github.com/engram-app/Engram/issues/3099)) ([7d8f326](https://github.com/engram-app/Engram/commit/7d8f32628ae0c9a0c5b693fb1d7f525f73c800ec))
* apply metrics role password at boot ([#3100](https://github.com/engram-app/Engram/issues/3100)) ([0bd156d](https://github.com/engram-app/Engram/commit/0bd156dabaa6775dc1709d86937f18de11c75b0d))
* B2 read note text from CRDT state ([#3098](https://github.com/engram-app/Engram/issues/3098)) ([cba1e8c](https://github.com/engram-app/Engram/commit/cba1e8c2a67f8cdb4468af6f7655a337cccbbce2))
* ChatGPT chat file import (P5 probe + P6 job), dark ([#3114](https://github.com/engram-app/Engram/issues/3114)) ([85dceb0](https://github.com/engram-app/Engram/commit/85dceb0dbae4613503f3f823c753172638076db6))
* dual-write index bookkeeping to state table ([#3067](https://github.com/engram-app/Engram/issues/3067)) ([331d502](https://github.com/engram-app/Engram/commit/331d50269fc8192d6fbd3371dd2cd3315558027c))
* **i18n:** translate new web-app and email strings ([#3108](https://github.com/engram-app/Engram/issues/3108)) ([9044615](https://github.com/engram-app/Engram/commit/90446157a12375ac0cfae13bd865384201e22efe))
* keyword read switch as a runtime flag ([#3111](https://github.com/engram-app/Engram/issues/3111)) ([fb44dda](https://github.com/engram-app/Engram/commit/fb44ddaad6983053e207dd48d6936a79cd7756a0))
* **kwsearch:** index gen 2, pairs, no-downtime rebuild ([#3095](https://github.com/engram-app/Engram/issues/3095)) ([126cd2e](https://github.com/engram-app/Engram/commit/126cd2e8215495ae04c0a01cab99eb9263e0e085))
* MCP Apps upload widget (P3, dark) ([#3109](https://github.com/engram-app/Engram/issues/3109)) ([27bc617](https://github.com/engram-app/Engram/commit/27bc6174e07ce6e837a160aeb4d64ca5082b5bd8))
* MCP attachment download ([#3083](https://github.com/engram-app/Engram/issues/3083)) ([0aba4fd](https://github.com/engram-app/Engram/commit/0aba4fd1e42844b3ad86793bcd1ad295a6f8c03a))
* MCP staged direct uploads (flag off) ([#3086](https://github.com/engram-app/Engram/issues/3086)) ([1876093](https://github.com/engram-app/Engram/commit/1876093d4e669997c77b3d759b0bbde21d39abb9))
* MCP upload links (P0, dark) ([#3087](https://github.com/engram-app/Engram/issues/3087)) ([ba7ab26](https://github.com/engram-app/Engram/commit/ba7ab269d5c0922a5bf9d6005c7e9a63cd2f7871))
* require plugin 1.43.0 for CRDT compaction ([#3101](https://github.com/engram-app/Engram/issues/3101)) ([a9ecd74](https://github.com/engram-app/Engram/commit/a9ecd74fd9df0721929fa6283e08fa058c378267))


### Bug Fixes

* CI red alert lists failed jobs and steps ([#3103](https://github.com/engram-app/Engram/issues/3103)) ([a745e54](https://github.com/engram-app/Engram/commit/a745e54431ca8b9228baff2c1cf3ee3c80e2fc4e))
* grant analytics owner USAGE on public ([#3096](https://github.com/engram-app/Engram/issues/3096)) ([b16f4e9](https://github.com/engram-app/Engram/commit/b16f4e97e7809ecf0eda101e312eb9dddc3984c0))
* pace inactivity mail under Resend limit ([#3118](https://github.com/engram-app/Engram/issues/3118)) ([d803e1d](https://github.com/engram-app/Engram/commit/d803e1d4f0669127cfc1e69033bdf391c25f3d16))
* single-file picker when mobile returns none ([#3112](https://github.com/engram-app/Engram/issues/3112)) ([fbfddf3](https://github.com/engram-app/Engram/commit/fbfddf33c0e5c7b4e8773b36bb0cf3fe72072e3a))
* tune Oban lifeline, embed, stager, buckets ([#3089](https://github.com/engram-app/Engram/issues/3089)) ([0a2ec64](https://github.com/engram-app/Engram/commit/0a2ec64f5fac17d4a4bf7e9571987317e7705b01))
* two random CI reds from the arm64 gate ([#3094](https://github.com/engram-app/Engram/issues/3094)) ([9f75919](https://github.com/engram-app/Engram/commit/9f75919f392f455856a7fd91757af7260df6ac66))
* widget probes storage CORS before redeem ([#3110](https://github.com/engram-app/Engram/issues/3110)) ([f40ef39](https://github.com/engram-app/Engram/commit/f40ef3942f5bdcaae370d8d24952221e440abbaf))

## [0.118.0](https://github.com/engram-app/Engram/compare/0.117.1...0.118.0) (2026-12-18)


### Features

* analytics partition role and create function ([#3070](https://github.com/engram-app/Engram/issues/3070)) ([de6a20d](https://github.com/engram-app/Engram/commit/de6a20d81874c93669945bcea26b64ce2e27cb50))
* boot and sign on the ECS task role ([#3071](https://github.com/engram-app/Engram/issues/3071)) ([209d32d](https://github.com/engram-app/Engram/commit/209d32d08e16855e9c58912e36af07b72a780e7b))
* **kwsearch:** host, disk, request and doc metrics ([#3034](https://github.com/engram-app/Engram/issues/3034)) ([a2a5014](https://github.com/engram-app/Engram/commit/a2a501477e7f9d3c71c17fa01509d9263b8e82aa))
* log stack location on Oban discard ([#3069](https://github.com/engram-app/Engram/issues/3069)) ([d397757](https://github.com/engram-app/Engram/commit/d397757b98618e10584b7f82649d3d2164ad576a))
* one canonical frontmatter serializer in Rust ([#3074](https://github.com/engram-app/Engram/issues/3074)) ([a52ae80](https://github.com/engram-app/Engram/commit/a52ae80e7921f0b1230ced840c8ae58224762b62))
* shadow compare quality and open ranks ([#3075](https://github.com/engram-app/Engram/issues/3075)) ([072965a](https://github.com/engram-app/Engram/commit/072965a8de8a9f6f5f592986924022899137c1f6))
* T2d move folder readers, blank live paths (off) ([#3073](https://github.com/engram-app/Engram/issues/3073)) ([07b92a5](https://github.com/engram-app/Engram/commit/07b92a54edc414abd0425c28f36712f992446b8f))


### Bug Fixes

* **kwsearch:** keep live doc count, no scrape walk ([#3072](https://github.com/engram-app/Engram/issues/3072)) ([113749d](https://github.com/engram-app/Engram/commit/113749d021e6e18c88dbe0cae8c4f043d99e62a8))

## [0.117.1](https://github.com/engram-app/Engram/compare/0.117.0...0.117.1) (2026-12-17)


### Bug Fixes

* flatten iodata texts before keyword feed NIF ([#3033](https://github.com/engram-app/Engram/issues/3033)) ([7185f1a](https://github.com/engram-app/Engram/commit/7185f1a9275e3bba7fab552f89a815d21cb2f5fd))
* kwsearch Block-WAND skips true top docs ([#3028](https://github.com/engram-app/Engram/issues/3028)) ([7a146ab](https://github.com/engram-app/Engram/commit/7a146ab671c0e214bad15b0169adacd735ced4cf))

## [0.117.0](https://github.com/engram-app/Engram/compare/0.116.0...0.117.0) (2026-12-17)


### Features

* B1 body-once shadow compare + drift classes ([#3019](https://github.com/engram-app/Engram/issues/3019)) ([106a33e](https://github.com/engram-app/Engram/commit/106a33e972a58a5f051b088fd0e8c675948c78b7))
* circuit breaker for kwsearch search legs ([#3025](https://github.com/engram-app/Engram/issues/3025)) ([53c32d3](https://github.com/engram-app/Engram/commit/53c32d3b89f9046fa6ea1a27d597880954b0e358))


### Bug Fixes

* keyword-only MMR with vectorless hits ([#3026](https://github.com/engram-app/Engram/issues/3026)) ([7d7fb38](https://github.com/engram-app/Engram/commit/7d7fb38b65412f5436eabc35895cc22d9cb470b2))
* kwsearch walk derives keyless note paths ([#3022](https://github.com/engram-app/Engram/issues/3022)) ([c4391f6](https://github.com/engram-app/Engram/commit/c4391f63f1cdadb0e4e34bbc9ebd890e529ec309))
* reconcile run lock on its own session ([#3023](https://github.com/engram-app/Engram/issues/3023)) ([60a747c](https://github.com/engram-app/Engram/commit/60a747cf4226eb47e2a978c06fddd916de8897ce))

## [0.116.0](https://github.com/engram-app/Engram/compare/0.115.1...0.116.0) (2026-12-16)


### Features

* 90-day retention for surface_active and metrics ([#2995](https://github.com/engram-app/Engram/issues/2995)) ([2491218](https://github.com/engram-app/Engram/commit/24912188c8eb3d600dde481c4dabd3ef7e5bc50a))
* attachment format v3 compression ([#3001](https://github.com/engram-app/Engram/issues/3001)) ([994490e](https://github.com/engram-app/Engram/commit/994490e3d65facda8eeb139e0882a5d168c62ddc))
* B0 crdt_text NIF, golden tests, drift audit ([#3009](https://github.com/engram-app/Engram/issues/3009)) ([5a9ca9c](https://github.com/engram-app/Engram/commit/5a9ca9c3bdcb18193ef4d7157b48e26376abaf53))
* label embed spend by actor and merged ([#2997](https://github.com/engram-app/Engram/issues/2997)) ([49e7abc](https://github.com/engram-app/Engram/commit/49e7abccf5cff1d511f097ae28087df9b2bf8496))
* seal attachment v3 in a web worker ([#3015](https://github.com/engram-app/Engram/issues/3015)) ([4ed51ab](https://github.com/engram-app/Engram/commit/4ed51abf771bb988f8e45cd97b9eadb816288a2f))


### Bug Fixes

* clamp insights surface_active to 90d ([#3016](https://github.com/engram-app/Engram/issues/3016)) ([7094a95](https://github.com/engram-app/Engram/commit/7094a95c0376bfbd9dd6188115ecd7dc0c8ac958))
* deterministic inflate gate tests ([#3011](https://github.com/engram-app/Engram/issues/3011)) ([de010af](https://github.com/engram-app/Engram/commit/de010af108775295db7d17eabb20e265584571ba)), closes [#3010](https://github.com/engram-app/Engram/issues/3010)
* kwsearch down falls back, never 500s ([#2992](https://github.com/engram-app/Engram/issues/2992)) ([0709187](https://github.com/engram-app/Engram/commit/070918783a735c787fe2a0e657e0dbed2a295b6f))
* log and count failed searches ([#3003](https://github.com/engram-app/Engram/issues/3003)) ([4b26bc8](https://github.com/engram-app/Engram/commit/4b26bc8529cb2ccfba6a9900325a655033c6ce24))
* share the v3 digest rule, 0 bytes ([#3014](https://github.com/engram-app/Engram/issues/3014)) ([7c6b066](https://github.com/engram-app/Engram/commit/7c6b066f8ea0dd4c9b6e9f29bc9dfaff0436e1e3))
* T1c trash purge isolation and fair discovery ([#2993](https://github.com/engram-app/Engram/issues/2993)) ([2601e6f](https://github.com/engram-app/Engram/commit/2601e6f19d5e2ba0ae52107602cac0a5e49486ce))
* warn only when the write guard is missing ([#2998](https://github.com/engram-app/Engram/issues/2998)) ([06e17f0](https://github.com/engram-app/Engram/commit/06e17f00c227f89f5d161f68718863df41db768c))


### Performance Improvements

* bound TrashPurge discovery per owner ([#3004](https://github.com/engram-app/Engram/issues/3004)) ([746d3f8](https://github.com/engram-app/Engram/commit/746d3f850e173f92e15def9c650127b753ac92c7))

## [0.115.1](https://github.com/engram-app/Engram/compare/0.115.0...0.115.1) (2026-12-16)


### Bug Fixes

* retry attachment fetch while verify pending ([#2986](https://github.com/engram-app/Engram/issues/2986)) ([b630fa9](https://github.com/engram-app/Engram/commit/b630fa9a8f39f5309632f797e0d172d6b1375a2e))
* verify_pending Retry-After 30 to 5 s ([#2990](https://github.com/engram-app/Engram/issues/2990)) ([d66fd49](https://github.com/engram-app/Engram/commit/d66fd497eb83027b6c5fe269455023a625ede41d))

## [0.115.0](https://github.com/engram-app/Engram/compare/0.114.1...0.115.0) (2026-12-16)


### Features

* shared direct-transfer protocol core ([#2978](https://github.com/engram-app/Engram/issues/2978)) ([2943e1b](https://github.com/engram-app/Engram/commit/2943e1b1901cbfa192fc3ae1287115672ef875ea))


### Bug Fixes

* **kwsearch:** reconcile page reads one page ([#2931](https://github.com/engram-app/Engram/issues/2931)) ([e894255](https://github.com/engram-app/Engram/commit/e8942555ea2c131f0b70bd516545da087ebf00c6))

## [0.114.1](https://github.com/engram-app/Engram/compare/0.114.0...0.114.1) (2026-12-16)


### Bug Fixes

* refuse malformed socket auth header ([#2969](https://github.com/engram-app/Engram/issues/2969)) ([268e5ef](https://github.com/engram-app/Engram/commit/268e5efcfc5acaa98aba45a24b57247829aff22f))


### Performance Improvements

* phase 2 T1b query shape (A2, A6) ([#2961](https://github.com/engram-app/Engram/issues/2961)) ([36dbc77](https://github.com/engram-app/Engram/commit/36dbc77ed6a87af2b37cc8829afc04868660b9c2))

## [0.114.0](https://github.com/engram-app/Engram/compare/0.113.1...0.114.0) (2026-12-13)


### Features

* attribute binary memory, collect after big frames ([#2959](https://github.com/engram-app/Engram/issues/2959)) ([884ad15](https://github.com/engram-app/Engram/commit/884ad15c95536cd3c9c75c384297a3e7e9c6874d))
* web direct-to-S3 attachment client ([#2963](https://github.com/engram-app/Engram/issues/2963)) ([66d5dc1](https://github.com/engram-app/Engram/commit/66d5dc1a1a763f79a6b1f7da0fcd2b72865e994e))


### Bug Fixes

* harden CI credentials ([#2904](https://github.com/engram-app/Engram/issues/2904)) ([516c26f](https://github.com/engram-app/Engram/commit/516c26f9095080909dce961b98b8beea3caf461d))
* **rls:** scope subscriptions_discovery to lookup ([#2966](https://github.com/engram-app/Engram/issues/2966)) ([fc54c5d](https://github.com/engram-app/Engram/commit/fc54c5df90235395312f274f43d1784af72c5ec7))
* send socket auth in a header ([#2967](https://github.com/engram-app/Engram/issues/2967)) ([acc8bba](https://github.com/engram-app/Engram/commit/acc8bbada78f0344e5f42e9f442773f7ae3532f2))


### Performance Improvements

* SQL phase 2 T1a covering and partial indexes ([#2960](https://github.com/engram-app/Engram/issues/2960)) ([704f328](https://github.com/engram-app/Engram/commit/704f328c1bbd11d7f680c01aa11868219e4d7f28))

## [0.113.1](https://github.com/engram-app/Engram/compare/0.113.0...0.113.1) (2026-12-13)


### Bug Fixes

* coalesce broadcast-driven tree re-reads ([#2955](https://github.com/engram-app/Engram/issues/2955)) ([ddcd953](https://github.com/engram-app/Engram/commit/ddcd9531949b3a25600e63474767116a035a6226))

## [0.113.0](https://github.com/engram-app/Engram/compare/0.112.0...0.113.0) (2026-12-12)


### Features

* direct-to-S3 attachment uploads (part 2) ([#2952](https://github.com/engram-app/Engram/issues/2952)) ([37351c3](https://github.com/engram-app/Engram/commit/37351c3b12ccd84ea3a65081ffa7b9c4b6bdc8ea))

## [0.112.0](https://github.com/engram-app/Engram/compare/0.111.0...0.112.0) (2026-12-12)


### Features

* **crdt:** compact bloated docs behind a lineage generation ([#2932](https://github.com/engram-app/Engram/issues/2932)) ([771392d](https://github.com/engram-app/Engram/commit/771392db7525c7bf99804b32399964e0694e2b35))
* enforce content security policy ([#2917](https://github.com/engram-app/Engram/issues/2917)) ([96bd293](https://github.com/engram-app/Engram/commit/96bd293fb75ccfa93eb382e27dca94de2de48ede))
* match local attachment digests in bulk ([#2940](https://github.com/engram-app/Engram/issues/2940)) ([99800e8](https://github.com/engram-app/Engram/commit/99800e86c4d09326d98463b2c5ef13a568a7c5fa))
* **search:** kwsearch bulk backfill, reconcile, shadow (P2 part 2) ([#2717](https://github.com/engram-app/Engram/issues/2717)) ([2d90b6b](https://github.com/engram-app/Engram/commit/2d90b6b53f3f0c9b9cb71c334cc19fd77f55ac9a))


### Bug Fixes

* bump serde_json past RUSTSEC advisories ([#2926](https://github.com/engram-app/Engram/issues/2926)) ([0fe6f83](https://github.com/engram-app/Engram/commit/0fe6f83266fdb4182920c2698ecd7011f88aecb0))
* **ci:** cap vitest workers on shared FastRaid VM ([#2942](https://github.com/engram-app/Engram/issues/2942)) ([00acb9d](https://github.com/engram-app/Engram/commit/00acb9db58f932832f1f71155cddffb2e787ac09))
* **crdt:** stable server client id per note ([#2928](https://github.com/engram-app/Engram/issues/2928)) ([aeee9d7](https://github.com/engram-app/Engram/commit/aeee9d7dcb4a38ae58924b0f529a371a3f38e3be))
* harden device linking and token revocation ([#2915](https://github.com/engram-app/Engram/issues/2915)) ([573a885](https://github.com/engram-app/Engram/commit/573a88543971a55d587b41fc0e405525cf7a8150))
* harden request limits and pre-auth checks ([#2910](https://github.com/engram-app/Engram/issues/2910)) ([867fc29](https://github.com/engram-app/Engram/commit/867fc2926c3850ed649198d827a21616b0282702))
* keep native-deep fuzz inside its time budget ([#2925](https://github.com/engram-app/Engram/issues/2925)) ([f2356bd](https://github.com/engram-app/Engram/commit/f2356bd6b1dca42b8f55c302a5665c4d4c6326ad))
* raise vitest timeouts to 20s in CI (stopgap) ([#2944](https://github.com/engram-app/Engram/issues/2944)) ([f69595b](https://github.com/engram-app/Engram/commit/f69595bf07127972edfb08b4be47458efa0dc93b))
* refuse note paths outside the vault ([#2920](https://github.com/engram-app/Engram/issues/2920)) ([e5ee5c6](https://github.com/engram-app/Engram/commit/e5ee5c6730179e55588c0f1e4f052c55b06f5e83))
* stale paths after folder move (backlinks, attachments, canary) ([#2930](https://github.com/engram-app/Engram/issues/2930)) ([2823a3e](https://github.com/engram-app/Engram/commit/2823a3e131e379ae8cecab1bab565b9ef137b839))
* **test:** cut peak test partition memory ([#2938](https://github.com/engram-app/Engram/issues/2938)) ([4d6a4e6](https://github.com/engram-app/Engram/commit/4d6a4e6bc2cf9894cd804150da8b010a9dba6788))


### Performance Improvements

* **ci:** move short mix jobs off heavy pool ([#2937](https://github.com/engram-app/Engram/issues/2937)) ([d812b63](https://github.com/engram-app/Engram/commit/d812b632dc94c57ae17d9bd4fce2b316db9221ec))

## [0.111.0](https://github.com/engram-app/Engram/compare/0.110.0...0.111.0) (2026-12-10)


### Features

* **db:** remove chunks code, self-host copy on (R4) ([#2824](https://github.com/engram-app/Engram/issues/2824)) ([64a477f](https://github.com/engram-app/Engram/commit/64a477f2c9fa6088b709fe9e34dad448ff3a3fda))
* **i18n:** translate new web-app and email strings ([#2901](https://github.com/engram-app/Engram/issues/2901)) ([8493801](https://github.com/engram-app/Engram/commit/849380139d173a5e60aef78f5785a0214d5063bb))
* server-side attachment verify and v2 writes ([#2902](https://github.com/engram-app/Engram/issues/2902)) ([3eaf94f](https://github.com/engram-app/Engram/commit/3eaf94f9a09289366e437fc0ebec0018ecc765e0))


### Bug Fixes

* bound CRDT update decoding ([#2906](https://github.com/engram-app/Engram/issues/2906)) ([e4dcb2b](https://github.com/engram-app/Engram/commit/e4dcb2b577adbaacb4a1d8e17d962fbcb0e7c2f4))
* limit_key in MCP refusal _meta ([#2919](https://github.com/engram-app/Engram/issues/2919)) ([7fbb505](https://github.com/engram-app/Engram/commit/7fbb505d185e980e454716cb630bb72bde28b965))
* plain wording in daily limit refusals ([#2905](https://github.com/engram-app/Engram/issues/2905)) ([e9770d9](https://github.com/engram-app/Engram/commit/e9770d9789c707e9c8b8cbe2852afdce66f92592))

## [0.110.0](https://github.com/engram-app/Engram/compare/0.109.1...0.110.0) (2026-12-10)


### Features

* attachment format v2 segments in engram_core ([#2898](https://github.com/engram-app/Engram/issues/2898)) ([d615b8b](https://github.com/engram-app/Engram/commit/d615b8be628c7a1fcff03cdd86b197a617a55c6d))
* daily limits clear message + interactions_per_day ([#2875](https://github.com/engram-app/Engram/issues/2875)) ([a6ee6a5](https://github.com/engram-app/Engram/commit/a6ee6a56d138687ce7ed73f355224b6e3b2a60fe))
* gzip large MCP and manifest replies ([#2870](https://github.com/engram-app/Engram/issues/2870)) ([cf666e1](https://github.com/engram-app/Engram/commit/cf666e1ac63a0736315e3b3c3508a80280246be3))
* gzip Pyroscope push, ETag on attachments ([#2881](https://github.com/engram-app/Engram/issues/2881)) ([7c5eedb](https://github.com/engram-app/Engram/commit/7c5eedb4eed5f559bcb67b7efd845c31b84b9a03))
* **mcp:** get_notes format argument and notice ([#2880](https://github.com/engram-app/Engram/issues/2880)) ([ab06555](https://github.com/engram-app/Engram/commit/ab065554ca8b3a0a991fab225b2476508b06dd28))
* meter reply bytes per account ([#2871](https://github.com/engram-app/Engram/issues/2871)) ([d8ee62e](https://github.com/engram-app/Engram/commit/d8ee62ed46c625434f8ee9d0481e20cfe8fda276))


### Bug Fixes

* create_note drops blanks before frontmatter ([#2886](https://github.com/engram-app/Engram/issues/2886)) ([bede2d7](https://github.com/engram-app/Engram/commit/bede2d7845544ebf17b016816a3403d119208426))
* **logging:** ship the tls_pq boot line to Loki ([#2877](https://github.com/engram-app/Engram/issues/2877)) ([2406a3c](https://github.com/engram-app/Engram/commit/2406a3c5dbaa050509b29465732cbe5557c0be61))
* refuse invalid .canvas writes, no heading ([#2894](https://github.com/engram-app/Engram/issues/2894)) ([96bbba3](https://github.com/engram-app/Engram/commit/96bbba34686fec1bd2e7932b3ede3542766bf767))
* stamp OAuth grant last used on MCP calls ([#2887](https://github.com/engram-app/Engram/issues/2887)) ([a9e902a](https://github.com/engram-app/Engram/commit/a9e902ae630fb7f12736958d1ededd73ca8c268b))
* **test:** bound code-point test memory, cap partitions ([#2885](https://github.com/engram-app/Engram/issues/2885)) ([c18d83c](https://github.com/engram-app/Engram/commit/c18d83c89973e17cdaade2e0b7488f30f5a1de2f))
* treat OK as a loanword in i18n ([#2900](https://github.com/engram-app/Engram/issues/2900)) ([ca739af](https://github.com/engram-app/Engram/commit/ca739afac06b3544542788c9088c034ea93db291))

## [0.109.1](https://github.com/engram-app/Engram/compare/0.109.0...0.109.1) (2026-12-09)


### Bug Fixes

* **release:** ship OTP 29 / Elixir 1.20 ([#2866](https://github.com/engram-app/Engram/issues/2866)) ([e48275d](https://github.com/engram-app/Engram/commit/e48275d7c3971050aed8536ba83be3b39641ce54))

## [0.109.0](https://github.com/engram-app/Engram/compare/0.108.0...0.109.0) (2026-12-09)


### Features

* **billing:** dunning pattern for failed renewals ([#2830](https://github.com/engram-app/Engram/issues/2830)) ([8dde155](https://github.com/engram-app/Engram/commit/8dde155179451282a3f29848fd06340b705a4a27))
* folder moves drop cascade fallbacks ([#2816](https://github.com/engram-app/Engram/issues/2816)) ([5675130](https://github.com/engram-app/Engram/commit/5675130bb11971a8d86ace6709dca789cfc54bb7))
* **i18n:** translate new web-app and email strings ([#2862](https://github.com/engram-app/Engram/issues/2862)) ([f282f1c](https://github.com/engram-app/Engram/commit/f282f1c165976053479540dd7e0c56f7752ba28f))


### Bug Fixes

* **deps:** bump y_ex to 0.14.0 for yrs 0.28.2 ([#2860](https://github.com/engram-app/Engram/issues/2860)) ([100166b](https://github.com/engram-app/Engram/commit/100166bc43492e4bb152f63bb84c7baf459f97e0))
* drop stale ledger answer on mark_done ([#2865](https://github.com/engram-app/Engram/issues/2865)) ([e81caaa](https://github.com/engram-app/Engram/commit/e81caaa2510e8f54a002ed066d0a266d97cac614))
* pace legal notices, snooze on Resend 429 ([#2864](https://github.com/engram-app/Engram/issues/2864)) ([2a3f372](https://github.com/engram-app/Engram/commit/2a3f3721bc3c9feacc25ed895549b6923c5d90d4))


### Performance Improvements

* count rename-attributed embed spend ([#2820](https://github.com/engram-app/Engram/issues/2820)) ([ab6d48c](https://github.com/engram-app/Engram/commit/ab6d48c6b8cb1707f3d7f15c1c57a9cac68e0297))

## [0.108.0](https://github.com/engram-app/Engram/compare/0.107.1...0.108.0) (2026-12-08)


### Features

* **i18n:** translate new web-app and email strings ([#2842](https://github.com/engram-app/Engram/issues/2842)) ([c4c2bdf](https://github.com/engram-app/Engram/commit/c4c2bdf2f17d6d5b726b71fb2f343e57f4fac7ee))


### Bug Fixes

* add privacy policy 2026-12-05 manifest ([#2833](https://github.com/engram-app/Engram/issues/2833)) ([1905d91](https://github.com/engram-app/Engram/commit/1905d914676c2032007039d110c4331d7860a7fd))
* **ci:** scope _build cache restore to main ([#2828](https://github.com/engram-app/Engram/issues/2828)) ([4201cd5](https://github.com/engram-app/Engram/commit/4201cd51f44d4d6946bb1bb37068b1a21b18b691))
* **dev:** bind dev DB ports to localhost ([#2851](https://github.com/engram-app/Engram/issues/2851)) ([7a3730e](https://github.com/engram-app/Engram/commit/7a3730e108398440a554e82cc94bc03f31b881f4))
* **e2e:** don't double-load plugin on restart ([#2850](https://github.com/engram-app/Engram/issues/2850)) ([363827e](https://github.com/engram-app/Engram/commit/363827ebf1dc03bf479d556d86458bcc42f6967b))
* **e2e:** retry Clerk calls on dropped connections ([#2849](https://github.com/engram-app/Engram/issues/2849)) ([1d2d4bc](https://github.com/engram-app/Engram/commit/1d2d4bc0d97d28a808bf99a557173a164479a9f9))
* pin lang_detect peak test to one thread ([#2839](https://github.com/engram-app/Engram/issues/2839)) ([19ea638](https://github.com/engram-app/Engram/commit/19ea6380466b6a304c7e49cd9939132aa3f3bade))
* preflight reads collection info on a miss ([#2831](https://github.com/engram-app/Engram/issues/2831)) ([c854c7d](https://github.com/engram-app/Engram/commit/c854c7d11a394ddca10be4c02ab998036211a32d))
* **release:** raise rollback floor to 0.107.1 ([#2821](https://github.com/engram-app/Engram/issues/2821)) ([e767cb3](https://github.com/engram-app/Engram/commit/e767cb3952911863a65d3a400482bd2eb7eaa78f))
* run native leak checks in sync modules ([#2845](https://github.com/engram-app/Engram/issues/2845)) ([e1de02c](https://github.com/engram-app/Engram/commit/e1de02c5d889c1024e8d59b9f7baaa65eae05103))
* tag delete base check metric with outcome ([#2840](https://github.com/engram-app/Engram/issues/2840)) ([30ffe95](https://github.com/engram-app/Engram/commit/30ffe9555f4e1aa6d1afc10cf2c0640ac3eda3fd))
* **test:** reset done cache in UtcSessionTest ([#2847](https://github.com/engram-app/Engram/issues/2847)) ([686e28f](https://github.com/engram-app/Engram/commit/686e28f83dccaaae82aa1cda3d750f9612053fee)), closes [#2846](https://github.com/engram-app/Engram/issues/2846)
* unaccounted memory from cgroup, export allocator size ([#2843](https://github.com/engram-app/Engram/issues/2843)) ([ab6d8a8](https://github.com/engram-app/Engram/commit/ab6d8a81adf5aee02d01ba75d1395d6a529d6c25))


### Performance Improvements

* escape get_notes bodies once, GC after send ([#2855](https://github.com/engram-app/Engram/issues/2855)) ([5fdd9a8](https://github.com/engram-app/Engram/commit/5fdd9a830b8852426f0121ead8b190888be57565))

## [0.107.1](https://github.com/engram-app/Engram/compare/0.107.0...0.107.1) (2026-12-06)


### Performance Improvements

* **db:** per-note LATERAL chunk_points counts ([#2826](https://github.com/engram-app/Engram/issues/2826)) ([a9573a4](https://github.com/engram-app/Engram/commit/a9573a4c06bb40b7cfb687cb71bc08ab79c05be4))

## [0.107.0](https://github.com/engram-app/Engram/compare/0.106.0...0.107.0) (2026-12-05)


### Features

* **db:** read chunk_points, gate chunks writes ([#2806](https://github.com/engram-app/Engram/issues/2806)) ([6ab9415](https://github.com/engram-app/Engram/commit/6ab9415c7009a402d62625ba53179c7f2801900f))


### Bug Fixes

* discard embed of a note deleted mid-job ([#2802](https://github.com/engram-app/Engram/issues/2802)) ([85945ae](https://github.com/engram-app/Engram/commit/85945ae90e9aa5fef760a46fb3267f3f8b5ed551))
* refuse a delete based on a stale note ([#2814](https://github.com/engram-app/Engram/issues/2814)) ([f2f9e9d](https://github.com/engram-app/Engram/commit/f2f9e9dbef94727420650071113c9e2d1c75342b))


### Performance Improvements

* cheaper web note paths ([#2801](https://github.com/engram-app/Engram/issues/2801)) ([778b573](https://github.com/engram-app/Engram/commit/778b5735cafe0a726cf0c3d72d36ead16174ae09))
* cheaper worker index path ([#2797](https://github.com/engram-app/Engram/issues/2797)) ([2214b58](https://github.com/engram-app/Engram/commit/2214b58bd33bd38a4461cdc548e92f5caa15b7eb))

## [0.106.0](https://github.com/engram-app/Engram/compare/0.105.0...0.106.0) (2026-12-05)


### Features

* dark trash purge strips 30-day-old trash ([#2769](https://github.com/engram-app/Engram/issues/2769)) ([2873e7a](https://github.com/engram-app/Engram/commit/2873e7a9fc92301e58a9f3436eaf5d94ac55366d))
* dedup doc updates, drop cross-vault index entries ([#2785](https://github.com/engram-app/Engram/issues/2785)) ([e5e5e3d](https://github.com/engram-app/Engram/commit/e5e5e3d28565e5761c25cbff4101f3e447dcf6f9))
* ENGRAM_SKIP_NIF skips the NIF build ([#2783](https://github.com/engram-app/Engram/issues/2783)) ([3646326](https://github.com/engram-app/Engram/commit/36463263b940b52b536d9d340e2088b8857b929c))
* order bulk creates behind live writes ([#2789](https://github.com/engram-app/Engram/issues/2789)) ([d8be7f0](https://github.com/engram-app/Engram/commit/d8be7f047d46fbf5054d191c375afa3c08d47962))


### Bug Fixes

* bulk-seed the large-folder recall test ([#2777](https://github.com/engram-app/Engram/issues/2777)) ([37eb1f8](https://github.com/engram-app/Engram/commit/37eb1f85a843748ebd4935cd665f161db219b14a)), closes [#2775](https://github.com/engram-app/Engram/issues/2775)
* embed on settle, stop recap requeue loop ([#2788](https://github.com/engram-app/Engram/issues/2788)) ([688764b](https://github.com/engram-app/Engram/commit/688764b642874a8ef94ddf17073c43ea8b177571))
* heal must not overwrite newer name terms ([#2778](https://github.com/engram-app/Engram/issues/2778)) ([f3e9f01](https://github.com/engram-app/Engram/commit/f3e9f01ed4a5c7f917b43ff6d3699fe0c5a05960))
* name_terms lock order; drop rustls-pemfile ([#2776](https://github.com/engram-app/Engram/issues/2776)) ([2ba77d0](https://github.com/engram-app/Engram/commit/2ba77d0330ac69dac557ecfe6728bf17027c2aee))
* pin trash purge plan test against heap order ([#2782](https://github.com/engram-app/Engram/issues/2782)) ([afe1bf7](https://github.com/engram-app/Engram/commit/afe1bf7e35d0a6f23a7ba806bba5b0559c0c7222))
* raise /dev/shm for CI Postgres ([#2790](https://github.com/engram-app/Engram/issues/2790)) ([0e43a72](https://github.com/engram-app/Engram/commit/0e43a72d49190ca2845653e8f00676eb03d1b82c))
* rank typed edits of new notes live ([#2804](https://github.com/engram-app/Engram/issues/2804)) ([97b397e](https://github.com/engram-app/Engram/commit/97b397e418a2c6a3ea77ebf9863daf09e2e7b829))
* ship forensic info lines to Loki ([#2803](https://github.com/engram-app/Engram/issues/2803)) ([127214b](https://github.com/engram-app/Engram/commit/127214b39c0896293e1fad3e2b8e567b2178ce3e))
* wipe note version blobs on account delete ([#2805](https://github.com/engram-app/Engram/issues/2805)) ([c6ee9f6](https://github.com/engram-app/Engram/commit/c6ee9f6cbdd417bda5607418d958b2512c537654))


### Performance Improvements

* drop unshipped log lines at source ([#2787](https://github.com/engram-app/Engram/issues/2787)) ([733e0e9](https://github.com/engram-app/Engram/commit/733e0e991e3bd99228ce5db1f8e5c6bd19bc3cd8))
* parse each note once on the index path ([#2791](https://github.com/engram-app/Engram/issues/2791)) ([4ce2731](https://github.com/engram-app/Engram/commit/4ce2731a70aaabf268f6198714b752c1d20cd0f7))

## [0.105.0](https://github.com/engram-app/Engram/compare/0.104.0...0.105.0) (2026-12-04)


### Features

* **db:** chunk_points expand for chunks retirement ([#2760](https://github.com/engram-app/Engram/issues/2760)) ([5bd588f](https://github.com/engram-app/Engram/commit/5bd588ff9eb6f228d084fca8f90d0c928cf3295b))
* **notes:** validate the live folder ref check ([#2766](https://github.com/engram-app/Engram/issues/2766)) ([7272ee2](https://github.com/engram-app/Engram/commit/7272ee2fcc95fc1524ef36613c459803842c093a))


### Bug Fixes

* crypto hardening (RDS TLS, JWT, webhooks) ([#2761](https://github.com/engram-app/Engram/issues/2761)) ([780bdc7](https://github.com/engram-app/Engram/commit/780bdc73c6eed6d88a8d0383c2af45e91a07ef73))
* **e2e:** keep Obsidian profile on test_82 restart ([#2764](https://github.com/engram-app/Engram/issues/2764)) ([6168542](https://github.com/engram-app/Engram/commit/6168542168be234110f520dc225b36c968da3991))
* **e2e:** quit Obsidian gracefully on keep_config ([#2765](https://github.com/engram-app/Engram/issues/2765)) ([5528ef5](https://github.com/engram-app/Engram/commit/5528ef5047193027814a69d1fe949518d7874ece))

## [0.104.0](https://github.com/engram-app/Engram/compare/0.103.0...0.104.0) (2026-12-03)


### Features

* **analytics:** 90-day raw event retention ([#2757](https://github.com/engram-app/Engram/issues/2757)) ([46b54bf](https://github.com/engram-app/Engram/commit/46b54bf0d71e57a4994038a3dba3bcc63acc4cb2))
* **notes:** live notes must name a folder row (Q3) ([#2754](https://github.com/engram-app/Engram/issues/2754)) ([6761254](https://github.com/engram-app/Engram/commit/67612546c7b9463c1bd09eef1db6814da9dc902f))


### Bug Fixes

* **oauth:** no analytics event per token refresh ([#2758](https://github.com/engram-app/Engram/issues/2758)) ([a15fa07](https://github.com/engram-app/Engram/commit/a15fa079bcce28ea01ef467e8126125d573c8297))
* **release:** flush the repack exit line ([#2752](https://github.com/engram-app/Engram/issues/2752)) ([b76f626](https://github.com/engram-app/Engram/commit/b76f626b91f21cd37ef6c52c8d923805d6cb4e73))
* **search:** stop writing display_ct for big notes ([#2755](https://github.com/engram-app/Engram/issues/2755)) ([9b096c1](https://github.com/engram-app/Engram/commit/9b096c1b746190c254fb6d8656d4b0a2bc7484d0))


### Performance Improvements

* **db:** audit index adds and duplicate drops ([#2756](https://github.com/engram-app/Engram/issues/2756)) ([f8a12e6](https://github.com/engram-app/Engram/commit/f8a12e62085c40b22abc7691578d1af15d976327))

## [0.103.0](https://github.com/engram-app/Engram/compare/0.102.0...0.103.0) (2026-12-03)


### Features

* release Q1 cascade log and keyless welcome seed ([#2750](https://github.com/engram-app/Engram/issues/2750)) ([982272c](https://github.com/engram-app/Engram/commit/982272c5d0ab862e4dd9ddd9119b169fb3c76716))
* **release:** automated one-off pg_repack of notes ([#2740](https://github.com/engram-app/Engram/issues/2740)) ([d5918e9](https://github.com/engram-app/Engram/commit/d5918e96c988339d1971a42cebcfde23a3b914c6))

## [0.102.0](https://github.com/engram-app/Engram/compare/0.101.1...0.102.0) (2026-12-03)


### Features

* **notes:** release P, drop the notes path keys ([#2747](https://github.com/engram-app/Engram/issues/2747)) ([ba91d1b](https://github.com/engram-app/Engram/commit/ba91d1b9f773aa9b6c0b094670374c3da8ca3070))

## [0.101.1](https://github.com/engram-app/Engram/compare/0.101.0...0.101.1) (2026-12-02)


### Bug Fixes

* **ci:** rebuild on rerun when the sha image is missing ([#2744](https://github.com/engram-app/Engram/issues/2744)) ([1b4e266](https://github.com/engram-app/Engram/commit/1b4e2662fb1f661deb9d556817f98437ea780bf8))
* **notes:** find keyless notes in batch reads ([#2745](https://github.com/engram-app/Engram/issues/2745)) ([ab327e9](https://github.com/engram-app/Engram/commit/ab327e9759c2a70816de72e5648e4557a6d8b85a))
* **notes:** key legacy notes before names-only reads ([#2741](https://github.com/engram-app/Engram/issues/2741)) ([7767b7d](https://github.com/engram-app/Engram/commit/7767b7dfc2a3693b48e683f71c918d3320f97600))

## [0.101.0](https://github.com/engram-app/Engram/compare/0.100.0...0.101.0) (2026-12-02)


### Features

* **notes:** release O, stop reading notes path-key columns ([#2739](https://github.com/engram-app/Engram/issues/2739)) ([09b9dc8](https://github.com/engram-app/Engram/commit/09b9dc86fcdd2c98eafef8921365504a8f7e4a96))


### Bug Fixes

* **notes:** canvases sync as structure, not text ([#2737](https://github.com/engram-app/Engram/issues/2737)) ([b511f63](https://github.com/engram-app/Engram/commit/b511f63176d973b237f79e451a8c091d00cc9926))

## [0.100.0](https://github.com/engram-app/Engram/compare/0.99.0...0.100.0) (2026-11-30)


### Features

* **notes:** release N, stop writing path_* on live notes ([#2732](https://github.com/engram-app/Engram/issues/2732)) ([e254ce2](https://github.com/engram-app/Engram/commit/e254ce24abdfd79430f0251abdb0d37b2d97160a))


### Bug Fixes

* **links:** bound shortest and keyless link candidates ([#2730](https://github.com/engram-app/Engram/issues/2730)) ([a053a2e](https://github.com/engram-app/Engram/commit/a053a2e9c76807ec4ae44364a784fb0e6eef21f1))
* **notes:** read location fields in every partial note select ([#2734](https://github.com/engram-app/Engram/issues/2734)) ([b5e2688](https://github.com/engram-app/Engram/commit/b5e2688b917b7fa49ac1f07e4b331d25255d9eae))

## [0.99.0](https://github.com/engram-app/Engram/compare/0.98.0...0.99.0) (2026-11-29)


### Features

* **notes:** release M, read note paths from folder row and name ([#2729](https://github.com/engram-app/Engram/issues/2729)) ([95708ec](https://github.com/engram-app/Engram/commit/95708ec3e4eaf8b8f5277610b38e562477540d20))


### Bug Fixes

* **crdt:** occupied for a text-equal rival genesis ([#2724](https://github.com/engram-app/Engram/issues/2724)) ([2f47a8b](https://github.com/engram-app/Engram/commit/2f47a8be042cbc68a0f6dd5ef49f8d636d85ef83))
* **crdt:** reply id_conflict when a path is taken ([#2722](https://github.com/engram-app/Engram/issues/2722)) ([a288412](https://github.com/engram-app/Engram/commit/a288412ba5594c239c745441738a84dd95ebd9a2))
* **notes:** savepoint move_note's write ([#2726](https://github.com/engram-app/Engram/issues/2726)) ([a9e28c9](https://github.com/engram-app/Engram/commit/a9e28c906e42b097bbb1ecf07ace4a7feb554242))


### Performance Improvements

* **search:** post-filter large folder scopes ([#2727](https://github.com/engram-app/Engram/issues/2727)) ([555443c](https://github.com/engram-app/Engram/commit/555443ca83aef0095e93f55354b03822b7de3bdb))

## [0.98.0](https://github.com/engram-app/Engram/compare/0.97.0...0.98.0) (2026-11-27)


### Features

* **kwsearch:** Tantivy keyword service and backend (P2 part 1) ([#2713](https://github.com/engram-app/Engram/issues/2713)) ([19a7389](https://github.com/engram-app/Engram/commit/19a73899dad2aefa4fed0dcae42a0f49f8fb59a0))


### Bug Fixes

* **entrypoint:** unset MIGRATOR_DATABASE_URL before exec ([#2720](https://github.com/engram-app/Engram/issues/2720)) ([5d5c0d7](https://github.com/engram-app/Engram/commit/5d5c0d747efc1026942ef3dbbf39325d77ad8918))

## [0.97.0](https://github.com/engram-app/Engram/compare/0.96.0...0.97.0) (2026-11-27)


### Tests

* fix keyword-equivalence deadlock and huge-notes tmp collision ([#2716](https://github.com/engram-app/Engram/issues/2716)) ([ef97474](https://github.com/engram-app/Engram/commit/ef97474fa43e941ba654fce8bde4f631a1d351d4))

## [0.96.0](https://github.com/engram-app/Engram/compare/0.95.0...0.96.0) (2026-11-26)


### Features

* **search:** embed queries with voyage-4-large on all plans ([#2708](https://github.com/engram-app/Engram/issues/2708)) ([37ae788](https://github.com/engram-app/Engram/commit/37ae788fe9a58bcaabf2554dd3c31e417bc3e6ab))
* **search:** KeywordStore seam + filter telemetry (P1) ([#2709](https://github.com/engram-app/Engram/issues/2709)) ([1b979bc](https://github.com/engram-app/Engram/commit/1b979bc7c43f1ab415181b4bad29ac9eadeb7cd3))


### Bug Fixes

* retry a closed Voyage query conn once ([#2711](https://github.com/engram-app/Engram/issues/2711)) ([13ea82f](https://github.com/engram-app/Engram/commit/13ea82f11a9fc2fcf3b77c561344798e65c6775d))

## [0.95.0](https://github.com/engram-app/Engram/compare/0.94.0...0.95.0) (2026-11-25)


### Features

* **flags:** read service flags from a reviewed file ([#2704](https://github.com/engram-app/Engram/issues/2704)) ([539d0ec](https://github.com/engram-app/Engram/commit/539d0ec2588ef3b631163c32e6ab861afc1c3b60))


### Bug Fixes

* **auth:** retry Clerk user.deleted on failed delete ([#2692](https://github.com/engram-app/Engram/issues/2692)) ([c1c3ea4](https://github.com/engram-app/Engram/commit/c1c3ea45b733288b78bf6a5e68fc65916240e919))
* **folders:** broadcast folders.batch on rename ([#2693](https://github.com/engram-app/Engram/issues/2693)) ([2d2e72f](https://github.com/engram-app/Engram/commit/2d2e72fa074d4b819733a5530082a64770362e5c))

## [0.94.0](https://github.com/engram-app/Engram/compare/0.93.0...0.94.0) (2026-11-25)


### Features

* **crdt:** name the note behind the bloat alert ([#2676](https://github.com/engram-app/Engram/issues/2676)) ([15dedb5](https://github.com/engram-app/Engram/commit/15dedb5d39e30ffa3e3062ee5fb0701ba6d03571))


### Performance Improvements

* **notes:** stop repeating work on every note change ([#2691](https://github.com/engram-app/Engram/issues/2691)) ([aa4e427](https://github.com/engram-app/Engram/commit/aa4e427ead47481aec1409d049b680fb14c73ae6))

## [0.93.0](https://github.com/engram-app/Engram/compare/0.92.0...0.93.0) (2026-11-22)


### Features

* **sync:** store file times from CRDT frames ([#2683](https://github.com/engram-app/Engram/issues/2683)) ([60160db](https://github.com/engram-app/Engram/commit/60160db05768e905727f39fc09fefbf02c80d2f8))


### Performance Improvements

* **native:** faster, lighter keyword encode and NIF scheduling ([#2682](https://github.com/engram-app/Engram/issues/2682)) ([587847e](https://github.com/engram-app/Engram/commit/587847e306f46890d381967f0608095e00db5519))

## [0.92.0](https://github.com/engram-app/Engram/compare/0.91.0...0.92.0) (2026-11-21)


### Features

* **db:** drop the file-time doubles (R25 contract c) ([#2627](https://github.com/engram-app/Engram/issues/2627)) ([6524f08](https://github.com/engram-app/Engram/commit/6524f086a3ea030b42f61b87b93d6bfd80ee6717))
* **metrics:** per-call NIF duration and input histograms ([#2681](https://github.com/engram-app/Engram/issues/2681)) ([aec2ea5](https://github.com/engram-app/Engram/commit/aec2ea5f6160e1239552512049424f1c3d645f23))


### Bug Fixes

* **logs:** tell an over-budget client to back off ([#2680](https://github.com/engram-app/Engram/issues/2680)) ([265bef3](https://github.com/engram-app/Engram/commit/265bef387be6a078d1a66525ea54153d22dcbaa7))

## [0.91.0](https://github.com/engram-app/Engram/compare/0.90.0...0.91.0) (2026-11-20)


### Features

* **folders:** delete folder markers once markers stop ([#2652](https://github.com/engram-app/Engram/issues/2652)) ([e362467](https://github.com/engram-app/Engram/commit/e362467679bbdedf1ffde6419332522b73ad6764))
* **folders:** stop the attachment cascade (S6 step 6, E) ([#2647](https://github.com/engram-app/Engram/issues/2647)) ([3289696](https://github.com/engram-app/Engram/commit/32896966e1b966c489b4d06124013bb20d14fa0e))
* **folders:** stop writing folder marker rows ([#2649](https://github.com/engram-app/Engram/issues/2649)) ([26ac16f](https://github.com/engram-app/Engram/commit/26ac16f6654225537a9237f84c74c723b7499b15))
* **folders:** stop writing folders.full_path_hmac (S6 step 3 write stop) ([#2645](https://github.com/engram-app/Engram/issues/2645)) ([43130a5](https://github.com/engram-app/Engram/commit/43130a5e9ed0e5364eb890f9ff184258992028bf))
* **logs:** re-emit plugin os, app version and plugin version to Loki ([#2669](https://github.com/engram-app/Engram/issues/2669)) ([8bc51f8](https://github.com/engram-app/Engram/commit/8bc51f8bd88ede02427c7a4b5a28f3a9fc0199bb))

## [0.90.0](https://github.com/engram-app/Engram/compare/0.89.0...0.90.0) (2026-11-20)


### Features

* **attachments:** name reads for S6 step 6 (release D) ([#2640](https://github.com/engram-app/Engram/issues/2640)) ([bbc77f8](https://github.com/engram-app/Engram/commit/bbc77f8ebcdcaf0cd538d7c70c6c56c7b41c3d06))
* **folders:** list explicit folders from folders.explicit ([#2639](https://github.com/engram-app/Engram/issues/2639)) ([57b9fc0](https://github.com/engram-app/Engram/commit/57b9fc0fabc1c177a97c31e2ac7910fb7962dff7))
* **folders:** point root notes at the root row ([#2643](https://github.com/engram-app/Engram/issues/2643)) ([a9d1565](https://github.com/engram-app/Engram/commit/a9d1565a3f5290c3a31e7d821d6a4ed3f1f73e56))
* **folders:** read a root folder row as the root ([#2641](https://github.com/engram-app/Engram/issues/2641)) ([7e8a73d](https://github.com/engram-app/Engram/commit/7e8a73d1a4cb4637cd436ba954e3f2b9d3b5cb23))
* plugin lock, REST write budget, LF-normalized hash compare, lean unchanged push ([#2672](https://github.com/engram-app/Engram/issues/2672)) ([7482a4c](https://github.com/engram-app/Engram/commit/7482a4c7efbdf4637a283922a6e9ae97bcbbba53))


### Bug Fixes

* **ci:** claim e2e display windows by flock ([#2663](https://github.com/engram-app/Engram/issues/2663)) ([f8ef74b](https://github.com/engram-app/Engram/commit/f8ef74b00dc3ce6b7e6fc93a7efbd2a591e531fa))
* **ci:** retry bun version lookup via shared action ([#2666](https://github.com/engram-app/Engram/issues/2666)) ([ab4f35f](https://github.com/engram-app/Engram/commit/ab4f35f852b875abbed39866aff06b88a9ad3130))
* **crdt:** free the delete slot as it replies ([#2654](https://github.com/engram-app/Engram/issues/2654)) ([c1c9355](https://github.com/engram-app/Engram/commit/c1c935586eae3ca73b8bbb2975229cb9ee22a557))
* **folders:** a nested folder collision no longer crashes the rename ([#2661](https://github.com/engram-app/Engram/issues/2661)) ([fad26c7](https://github.com/engram-app/Engram/commit/fad26c70781a0fbd4481113597bfb43c211909fc))
* **folders:** find folder rows by chain, not full_path_hmac (S6 step 3 read) ([#2642](https://github.com/engram-app/Engram/issues/2642)) ([cac5912](https://github.com/engram-app/Engram/commit/cac59128333ff6dacb6d8e112b7395bf1b868d78))
* **mcp:** show moved notes at their shown path ([#2650](https://github.com/engram-app/Engram/issues/2650)) ([280d3bd](https://github.com/engram-app/Engram/commit/280d3bd2f0e12572c922adaa6e457016eb85f645))
* **notes:** a moved vault always reads names ([#2648](https://github.com/engram-app/Engram/issues/2648)) ([2cf05d7](https://github.com/engram-app/Engram/commit/2cf05d76a1093ed8e4d18ffa85746586f4ee725e))
* refuse header-less Obsidian clients at the plugin floor ([#2670](https://github.com/engram-app/Engram/issues/2670)) ([cd56895](https://github.com/engram-app/Engram/commit/cd56895cd10d5e33d7c4929d2cf0fecb53156cdd))
* **sync:** serve the moved-folder feed to every plugin ([#2673](https://github.com/engram-app/Engram/issues/2673)) ([d96d675](https://github.com/engram-app/Engram/commit/d96d67546daae82822462863c31e035a38511fb1))

## [0.89.0](https://github.com/engram-app/Engram/compare/0.88.0...0.89.0) (2026-11-18)


### Features

* **file-time:** stop writing the doubles (R25 contract b) ([#2626](https://github.com/engram-app/Engram/issues/2626)) ([131f1e0](https://github.com/engram-app/Engram/commit/131f1e0e9dcafb15ca005e514774c863729a40ea))
* **notes:** R8(e) drop notes body ciphertexts ([#2629](https://github.com/engram-app/Engram/issues/2629)) ([5b06192](https://github.com/engram-app/Engram/commit/5b06192bf01b4361acf94c2de4fa187660dcb973))


### Bug Fixes

* **crdt:** re-read the announce path after commit ([#2632](https://github.com/engram-app/Engram/issues/2632)) ([97b7158](https://github.com/engram-app/Engram/commit/97b7158085088956ae345268e08a39359f2fc175))
* **search:** per-user admission, pool busy=429 ([#2634](https://github.com/engram-app/Engram/issues/2634)) ([0f2b495](https://github.com/engram-app/Engram/commit/0f2b495b1e837d64e19f013de149c699aefbc751))
* **test:** isolate oauth rotation telemetry by pid ([#2638](https://github.com/engram-app/Engram/issues/2638)) ([ee08e6b](https://github.com/engram-app/Engram/commit/ee08e6bf9b16e92169feb993e40965714dc80c43))

## [0.88.0](https://github.com/engram-app/Engram/compare/0.87.1...0.88.0) (2026-11-17)


### Features

* **file-time:** twin is the authority (R25 contract a) ([#2625](https://github.com/engram-app/Engram/issues/2625)) ([65c2d7b](https://github.com/engram-app/Engram/commit/65c2d7b410c7550313e9d78f17ac46516cdd050f))
* **folders:** S5 write stop with old-plugin shim (release A, inert) ([#2609](https://github.com/engram-app/Engram/issues/2609)) ([104ec8a](https://github.com/engram-app/Engram/commit/104ec8a5269163be8469964e41c1c5d0696d576a))
* **notes:** R9 release E, gated note folder hash write stop + NULL batch ([#2522](https://github.com/engram-app/Engram/issues/2522)) ([64db9a3](https://github.com/engram-app/Engram/commit/64db9a3c4873b5951aa2f23bbd93889fc9938cb7))


### Bug Fixes

* **crdt:** answer a crdt_delete whose task dies ([#2614](https://github.com/engram-app/Engram/issues/2614)) ([6407557](https://github.com/engram-app/Engram/commit/640755752ce8bdd7366f6b492e5de16890eed53a))
* **crdt:** fan out checkpointed state to idle devices ([#2631](https://github.com/engram-app/Engram/issues/2631)) ([ed2cbc1](https://github.com/engram-app/Engram/commit/ed2cbc10588ac3c78c41b3bdfccf7c881341e24e))
* **folders:** claim index paths before the folder txn ([#2622](https://github.com/engram-app/Engram/issues/2622)) ([14dc2aa](https://github.com/engram-app/Engram/commit/14dc2aaf90a2842a115ed68426a0c8516a92258f))
* **folders:** key the name in every parent index ([#2635](https://github.com/engram-app/Engram/issues/2635)) ([11a0229](https://github.com/engram-app/Engram/commit/11a02295b5064e3934bd6fb4714a2b152e9c326c))
* **orphan-sweep:** pin trashed page to notes_path_tomb ([#2623](https://github.com/engram-app/Engram/issues/2623)) ([96a64a6](https://github.com/engram-app/Engram/commit/96a64a688ea5e4502966a207a7522bfe85341ad0))
* **search:** per-user search concurrency cap ([#2621](https://github.com/engram-app/Engram/issues/2621)) ([6c1d810](https://github.com/engram-app/Engram/commit/6c1d810cf306f76c29c5a80878ac1e2fdc77f241))

## [0.87.1](https://github.com/engram-app/Engram/compare/0.87.0...0.87.1) (2026-11-17)


### Bug Fixes

* **crdt:** retry a checkpoint that lost the stale-write race ([#2618](https://github.com/engram-app/Engram/issues/2618)) ([9bd34be](https://github.com/engram-app/Engram/commit/9bd34bed9d235f862ad20c852e835c86ed83df2c))

## [0.87.0](https://github.com/engram-app/Engram/compare/0.86.0...0.87.0) (2026-11-17)


### Features

* **folders:** read folders by their parent chain (Gap A) ([#2606](https://github.com/engram-app/Engram/issues/2606)) ([0714367](https://github.com/engram-app/Engram/commit/07143672f1a54c60c865eb8c2f441eddf0e57ee5))
* **folders:** S5 readers, folders moved without a cascade ([#2610](https://github.com/engram-app/Engram/issues/2610)) ([e8b600b](https://github.com/engram-app/Engram/commit/e8b600b8818f7ec60b6a5f4f1682e70c4733684b))
* **qdrant:** retire legacy payload indexes (R3b) ([#2605](https://github.com/engram-app/Engram/issues/2605)) ([2ba85be](https://github.com/engram-app/Engram/commit/2ba85beae41cb006f60c248c85e94842dff5a474))


### Bug Fixes

* **folders:** index-only walk probe per level ([#2616](https://github.com/engram-app/Engram/issues/2616)) ([98fe995](https://github.com/engram-app/Engram/commit/98fe995230552bb8a44ebcb6ffccdfa606dd4916))
* **sync:** emit folder_changed before attachment legs ([#2615](https://github.com/engram-app/Engram/issues/2615)) ([2f51731](https://github.com/engram-app/Engram/commit/2f51731bd306b88bfccad408291c20a315d4c4a7))


### Performance Improvements

* **orphan-sweep:** find tenants via the u facet ([#2608](https://github.com/engram-app/Engram/issues/2608)) ([812c6f6](https://github.com/engram-app/Engram/commit/812c6f6ca4e6d4f50a56a75c4478b6cd43bb9bbc))

## [0.86.0](https://github.com/engram-app/Engram/compare/0.85.0...0.86.0) (2026-11-16)


### Features

* per-user daily embed token ceiling with keyword fallback ([#2599](https://github.com/engram-app/Engram/issues/2599)) ([c8aec00](https://github.com/engram-app/Engram/commit/c8aec00277f17a5e62a7b494e9b8298c39783d71))


### Bug Fixes

* **links:** one rewrite chain per folder rename ([#2600](https://github.com/engram-app/Engram/issues/2600)) ([57fe03b](https://github.com/engram-app/Engram/commit/57fe03b2999d1d996db81733b383907b5496c295))
* **links:** parse get_notes outgoing links from read text ([#2601](https://github.com/engram-app/Engram/issues/2601)) ([3b8cb9c](https://github.com/engram-app/Engram/commit/3b8cb9cfff598182902cea6fc54b20dc65ba4e1d))
* **links:** table-escaped wikilink alias + attachment links in get_notes ([#2602](https://github.com/engram-app/Engram/issues/2602)) ([c87d1f8](https://github.com/engram-app/Engram/commit/c87d1f8cf5fe76e3917002b546f57ba5ab224ed4))

## [0.85.0](https://github.com/engram-app/Engram/compare/0.84.1...0.85.0) (2026-11-15)


### Features

* **links:** note_links.qualified expand + backfill (S4.6, Gap B) ([#2592](https://github.com/engram-app/Engram/issues/2592)) ([2a370f0](https://github.com/engram-app/Engram/commit/2a370f05affd3e7ea1db57583cdebe22e4ed6e88))

## [0.84.1](https://github.com/engram-app/Engram/compare/0.84.0...0.84.1) (2026-11-14)


### Bug Fixes

* **auth:** require a one-time setup token to claim a self-host admin (supersedes [#2459](https://github.com/engram-app/Engram/issues/2459)) ([#2538](https://github.com/engram-app/Engram/issues/2538)) ([e145696](https://github.com/engram-app/Engram/commit/e145696ede733db7e0b3e2db7b97aad18e0313de))
* **crdt:** LF-only markdown docs on the server + CRLF e2e ([#2585](https://github.com/engram-app/Engram/issues/2585)) ([ed82433](https://github.com/engram-app/Engram/commit/ed82433c55d390fc33f7aa418f05b8d3439f755e))
* editor and frontmatter follow-ups to [#2564](https://github.com/engram-app/Engram/issues/2564) ([#2579](https://github.com/engram-app/Engram/issues/2579)) ([bfd04a1](https://github.com/engram-app/Engram/commit/bfd04a1112de593632002716ca60ce6871192625))
* **mcp:** return content_hash on write, name the exact retry ([#2518](https://github.com/engram-app/Engram/issues/2518)) ([c0ba54a](https://github.com/engram-app/Engram/commit/c0ba54a0842fb25d629a5d90f8c391267295dcf9))

## [0.84.0](https://github.com/engram-app/Engram/compare/0.83.0...0.84.0) (2026-11-13)


### Features

* **notes:** S3 read switch, notes by folder row and name ([#2587](https://github.com/engram-app/Engram/issues/2587)) ([a5952f8](https://github.com/engram-app/Engram/commit/a5952f8accfb833940a0c3cf55431a82c4f1fbe4))


### Bug Fixes

* **notes:** S3 lookup drives its indexes under RLS ([#2589](https://github.com/engram-app/Engram/issues/2589)) ([60550dd](https://github.com/engram-app/Engram/commit/60550dd6ee09eef198455f8f8e9ebdd5dd5648c5))
* **notes:** S3 sends 0.83.0's lookup in an unmoved vault ([#2590](https://github.com/engram-app/Engram/issues/2590)) ([9050a40](https://github.com/engram-app/Engram/commit/9050a40b8380269f5e8f041950313138a3f4d4c7))


### Performance Improvements

* **links:** send only the union parts with keys ([#2584](https://github.com/engram-app/Engram/issues/2584)) ([6db368f](https://github.com/engram-app/Engram/commit/6db368f0fc57a1f1274b6fd979fa8a055ead7ffe))

## [0.83.0](https://github.com/engram-app/Engram/compare/0.82.0...0.83.0) (2026-11-12)


### Features

* **oauth:** record why a grant ended ([#2565](https://github.com/engram-app/Engram/issues/2565)) ([c79fc37](https://github.com/engram-app/Engram/commit/c79fc37e429f8be6093d2b08f99b6c4da659a91d))


### Bug Fixes

* **editor:** read the mount-parsed tree in text renderers ([#2580](https://github.com/engram-app/Engram/issues/2580)) ([1c49626](https://github.com/engram-app/Engram/commit/1c496267ab2bd1036b5160bd4ca30b9a7522e59c))
* inactivity delete waits for a final notice ([#2567](https://github.com/engram-app/Engram/issues/2567)) ([92cfaa6](https://github.com/engram-app/Engram/commit/92cfaa6be58a9e589a05bd3ba9621b1155ded5be))
* **index:** reuse legacy vectors across merged regroup ([#2573](https://github.com/engram-app/Engram/issues/2573)) ([5d4881b](https://github.com/engram-app/Engram/commit/5d4881b63c23d1bf0081b4a9ca537401102722fe))
* **oauth:** refuse userless refresh, end grants on delete ([#2574](https://github.com/engram-app/Engram/issues/2574)) ([9440015](https://github.com/engram-app/Engram/commit/94400152536dbfd3ef145103deec77e0506c55d1))
* **oban:** log retried attempts, fix discard state ([#2578](https://github.com/engram-app/Engram/issues/2578)) ([288d0d3](https://github.com/engram-app/Engram/commit/288d0d330bdaa86cdfca80cd9dcf7feacef56cc1))


### Performance Improvements

* **editor:** one incremental render core; mermaid on Pele ([#2564](https://github.com/engram-app/Engram/issues/2564)) ([f5da042](https://github.com/engram-app/Engram/commit/f5da042627b68aa93fc59067cb42be133e91a6ad))

## [0.82.0](https://github.com/engram-app/Engram/compare/0.81.0...0.82.0) (2026-11-11)


### Features

* **index:** path-free chunk inputs, rename is free (R3c) ([#2529](https://github.com/engram-app/Engram/issues/2529)) ([6debda4](https://github.com/engram-app/Engram/commit/6debda4496b345a06b75a546b3d74d9ebd86cb1a))
* **notes:** store note names and folder refs alongside paths (S2 expand) ([#2535](https://github.com/engram-app/Engram/issues/2535)) ([689cd0c](https://github.com/engram-app/Engram/commit/689cd0c5a8d1e364a2506a247651df5e5a34ab44))
* **qdrant:** immutable chunk payload, note filters via n (R3a) ([#2521](https://github.com/engram-app/Engram/issues/2521)) ([0ba37d4](https://github.com/engram-app/Engram/commit/0ba37d4c1c460be727b54497bcbfc59f20bcccdc))
* **release:** one rollback floor, checked at deploy ([#2526](https://github.com/engram-app/Engram/issues/2526)) ([c6fa524](https://github.com/engram-app/Engram/commit/c6fa524514522db4d0843bef930b6b36e225313a))
* **search:** name_terms recall leg for renamed titles and folders (S1) ([#2528](https://github.com/engram-app/Engram/issues/2528)) ([72d89e5](https://github.com/engram-app/Engram/commit/72d89e51532ccb920510cf86412f5786a4cdb1fe))


### Bug Fixes

* **index:** no O(note) work in the planning txn; batch get_many ([#2534](https://github.com/engram-app/Engram/issues/2534)) ([856a34f](https://github.com/engram-app/Engram/commit/856a34fa371722d145fe2174ea94c99b7558e1ff))
* **native:** one regex per thread, own cache pool ([#2559](https://github.com/engram-app/Engram/issues/2559)) ([c09bb07](https://github.com/engram-app/Engram/commit/c09bb070acc8e084ba38a63fd709fcbc032bf88e))
* sweep CIMD documents for active clients only ([#2562](https://github.com/engram-app/Engram/issues/2562)) ([a127333](https://github.com/engram-app/Engram/commit/a12733340547afcd13cfef7fe6763d6a86dbd0a4))

## [0.81.0](https://github.com/engram-app/Engram/compare/0.80.0...0.81.0) (2026-11-11)


### Features

* **channel:** folder_ops wire behind a runtime switch (S4 support) ([#2533](https://github.com/engram-app/Engram/issues/2533)) ([e874924](https://github.com/engram-app/Engram/commit/e8749242ee13432f51de7b9a0d12b9eaf3a07a42))
* **folders:** R9 release D, drop the notes_set_folder_ref triggers ([#2524](https://github.com/engram-app/Engram/issues/2524)) ([afb9dd7](https://github.com/engram-app/Engram/commit/afb9dd7debf1b89eb076c159a2a6a242140a7337))
* **notes:** R8(d) remove every reference to the notes body ciphertext columns ([#2513](https://github.com/engram-app/Engram/issues/2513)) ([7f9cf3c](https://github.com/engram-app/Engram/commit/7f9cf3ca431f6ac39b6b7573c010260a0a8a763d))


### Bug Fixes

* **migrations:** R8c repair, window, probe bugs ([#2550](https://github.com/engram-app/Engram/issues/2550)) ([c1ad13a](https://github.com/engram-app/Engram/commit/c1ad13a44e38eae88c376b93999016e872f2fc2d))
* **notes:** a by-path write with base_hash answers 409 instead of creating a duplicate ([#2539](https://github.com/engram-app/Engram/issues/2539)) ([6012182](https://github.com/engram-app/Engram/commit/60121829247a22e7afcfb6b6f885c36a92919e01))
* **notes:** diagnose create-race stale-base 409 ([#2548](https://github.com/engram-app/Engram/issues/2548)) ([65eb2db](https://github.com/engram-app/Engram/commit/65eb2dbfb44c8a01d3a52e68311a9ca797d8a7e0))
* **qdrant:** match a note's points by note id, path hash only without n ([#2515](https://github.com/engram-app/Engram/issues/2515)) ([bc0ca3f](https://github.com/engram-app/Engram/commit/bc0ca3fd74a74a742fcf6668c5bbcd651122182f))

## [0.80.0](https://github.com/engram-app/Engram/compare/0.79.1...0.80.0) (2026-11-11)


### Features

* **billing:** plan in the user menu and a Free upgrade footer ([#2547](https://github.com/engram-app/Engram/issues/2547)) ([37ebb07](https://github.com/engram-app/Engram/commit/37ebb0712289783078e740a75ca06cd42cd796d5))


### Bug Fixes

* **auth:** stop throttling shared IPs at sign-in ([#2542](https://github.com/engram-app/Engram/issues/2542)) ([06b6112](https://github.com/engram-app/Engram/commit/06b6112720b606aa8bab1a40170184414738c363))

## [0.79.1](https://github.com/engram-app/Engram/compare/0.79.0...0.79.1) (2026-11-11)


### Bug Fixes

* **migrations:** stop boot-crashing 15s checkouts ([#2545](https://github.com/engram-app/Engram/issues/2545)) ([da0a028](https://github.com/engram-app/Engram/commit/da0a0280fcbb61c1d65ead89e038631b85f8fa02))

## [0.79.0](https://github.com/engram-app/Engram/compare/0.78.1...0.79.0) (2026-11-10)


### Features

* **folders:** R9 folder hash read switch + write-stop prep ([#2508](https://github.com/engram-app/Engram/issues/2508)) ([ec33dc6](https://github.com/engram-app/Engram/commit/ec33dc6cc87a5cf49335d3474cd644162ba3f026))
* **notes:** R8(c) complete the body split before boot, drop the unsplit fallback ([#2505](https://github.com/engram-app/Engram/issues/2505)) ([080e3af](https://github.com/engram-app/Engram/commit/080e3af6140b68a4026d5eadd346901efaa4a5be))
* **qdrant:** report legacy v3 notes the n backfill skips ([#2509](https://github.com/engram-app/Engram/issues/2509)) ([850983e](https://github.com/engram-app/Engram/commit/850983ebf65f9270dcab15c14937cca5f0be5a41))


### Bug Fixes

* **ci:** per-runner temp files instead of shared /tmp ([#2531](https://github.com/engram-app/Engram/issues/2531)) ([7e0c093](https://github.com/engram-app/Engram/commit/7e0c093e741a8cca76d5530cb325288287e9438d))
* **folders:** cap web/MCP folder rename and batch move size (interim, [#2492](https://github.com/engram-app/Engram/issues/2492)) ([#2504](https://github.com/engram-app/Engram/issues/2504)) ([885761f](https://github.com/engram-app/Engram/commit/885761fa3fc95529f0bbcf6b675a4b3bc3f579e4))
* **folders:** remove the folder operation size cap ([#2525](https://github.com/engram-app/Engram/issues/2525)) ([52dccce](https://github.com/engram-app/Engram/commit/52dcccec2cb673eeac70512dc36250b65545f91e))
* **mcp:** describe base_hash on edit_note and append_to_note ([#2516](https://github.com/engram-app/Engram/issues/2516)) ([5f8d3c4](https://github.com/engram-app/Engram/commit/5f8d3c41b12c759e8de59c8d031f006c1ddef74c)), closes [#2506](https://github.com/engram-app/Engram/issues/2506)

## [0.78.1](https://github.com/engram-app/Engram/compare/0.78.0...0.78.1) (2026-11-07)


### Bug Fixes

* **notes:** refuse blind overwrites without base_hash ([#2486](https://github.com/engram-app/Engram/issues/2486)) ([5deca7e](https://github.com/engram-app/Engram/commit/5deca7eb0a18e59060f3d763ce00a4dc131411dd))
* **qdrant:** one fleet n backfill job, no snooze herd ([#2501](https://github.com/engram-app/Engram/issues/2501)) ([9cb8ced](https://github.com/engram-app/Engram/commit/9cb8ced5a1913ff16c23d7dbe0eca2f7b20990bc))

## [0.78.0](https://github.com/engram-app/Engram/compare/0.77.0...0.78.0) (2026-11-07)


### Features

* **folders:** R9.5 step 3 folder read switch ([#2485](https://github.com/engram-app/Engram/issues/2485)) ([1d34972](https://github.com/engram-app/Engram/commit/1d34972dd136f3781c7d461cc710b19e617e08a3))
* **notes:** R8(b2) stop writing notes body ciphertexts ([#2493](https://github.com/engram-app/Engram/issues/2493)) ([812ca66](https://github.com/engram-app/Engram/commit/812ca66ee48510dfdd0251dfa6c217d5a1da425b))

## [0.77.0](https://github.com/engram-app/Engram/compare/0.76.0...0.77.0) (2026-11-07)


### Features

* **qdrant:** note-id writer and n backfill ([#2476](https://github.com/engram-app/Engram/issues/2476)) ([5f04381](https://github.com/engram-app/Engram/commit/5f04381cd41ec2096ab6acfba754ee5044b10ce2))

## [0.76.0](https://github.com/engram-app/Engram/compare/0.75.0...0.76.0) (2026-11-07)


### Features

* **file-time:** R25 read switch to *_at twins ([#2474](https://github.com/engram-app/Engram/issues/2474)) ([74ac19e](https://github.com/engram-app/Engram/commit/74ac19ec70e4efff86763f3de0adde4bd983dada))
* **notes:** R8(b1) writers put body values directly ([#2472](https://github.com/engram-app/Engram/issues/2472)) ([364ec31](https://github.com/engram-app/Engram/commit/364ec31cecb9bc9282bc33a930bc31b82ab81bbe))
* **search:** note-id reader for the immutable chunk index (R1) ([#2433](https://github.com/engram-app/Engram/issues/2433)) ([016763d](https://github.com/engram-app/Engram/commit/016763d0d3bbbd74a6ab0109bfb239c7b77477be))


### Bug Fixes

* **attachments:** revive and re-point in one txn ([#2473](https://github.com/engram-app/Engram/issues/2473)) ([17bafc9](https://github.com/engram-app/Engram/commit/17bafc99e345255f0915e11e03a66e694caae695))
* **file-time:** round the exact double, FileTimes v3 ([#2484](https://github.com/engram-app/Engram/issues/2484)) ([d7961b8](https://github.com/engram-app/Engram/commit/d7961b8413293f241501cf6c656970998a2a8611))

## [0.75.0](https://github.com/engram-app/Engram/compare/0.74.0...0.75.0) (2026-11-06)


### Features

* **folders:** trustworthy folder_ref_id (expand) ([#2468](https://github.com/engram-app/Engram/issues/2468)) ([4841b8d](https://github.com/engram-app/Engram/commit/4841b8d0b7e1ac22d12e51613726fb2606cb0be9))
* **notes:** R8 read switch for the last body readers ([#2465](https://github.com/engram-app/Engram/issues/2465)) ([942a012](https://github.com/engram-app/Engram/commit/942a01266e08ff6eee0388a471403ae4644499cc))
* **notes:** writers set folder_ref_id directly ([#2471](https://github.com/engram-app/Engram/issues/2471)) ([5cc1f40](https://github.com/engram-app/Engram/commit/5cc1f403b1c7ac8420489e74b689bedb4ffb1d99))

## [0.74.0](https://github.com/engram-app/Engram/compare/0.73.0...0.74.0) (2026-11-06)


### Features

* **db:** file-time migrate-data (R25) ([#2458](https://github.com/engram-app/Engram/issues/2458)) ([67cd3fa](https://github.com/engram-app/Engram/commit/67cd3fa0ec1ccfbd8ba88ff38c6eef1c209f5934))
* **search:** Postgres filter resolver (R10.2, R10.3) ([#2431](https://github.com/engram-app/Engram/issues/2431)) ([681c9c1](https://github.com/engram-app/Engram/commit/681c9c106a8898be8572da081d1e9e428a7c71d9))


### Bug Fixes

* **ci:** fail ci on upstream-failure skips ([#2454](https://github.com/engram-app/Engram/issues/2454)) ([5b6d3fe](https://github.com/engram-app/Engram/commit/5b6d3fe19f7956ae6a169628634263312a0ede01))
* **ci:** surface sentry.io DNS sinkhole on runners ([#2464](https://github.com/engram-app/Engram/issues/2464)) ([0888bf1](https://github.com/engram-app/Engram/commit/0888bf11b6ce20efb86e5081bb62df4eefc3676a))
* **qdrant:** remove max_points_count 1.5M breaker ([#2338](https://github.com/engram-app/Engram/issues/2338)) ([df153f7](https://github.com/engram-app/Engram/commit/df153f7bd1f0295fbe4e240707da4ac22d3f5b33))

## [0.73.0](https://github.com/engram-app/Engram/compare/0.72.7...0.73.0) (2026-11-05)


### Features

* **db:** add file-time timestamptz (expand) ([#2445](https://github.com/engram-app/Engram/issues/2445)) ([b738d94](https://github.com/engram-app/Engram/commit/b738d94444245ba8111a4b22a09ed9b7a3334b2c))


### Bug Fixes

* **embed:** release crash stamp on every exit ([#2450](https://github.com/engram-app/Engram/issues/2450)) ([f606087](https://github.com/engram-app/Engram/commit/f606087c7cae49f968d4825d32af650f7487aa07))
* **indexing:** round fallback updated time up to the hour ([#2434](https://github.com/engram-app/Engram/issues/2434)) ([008c4f3](https://github.com/engram-app/Engram/commit/008c4f3b59f70b374ca32fbc91f9a9d12523184b))

## [0.72.7](https://github.com/engram-app/Engram/compare/0.72.6...0.72.7) (2026-11-05)


### Bug Fixes

* column-type audit correctness (scope, export reason, tier default) ([#2444](https://github.com/engram-app/Engram/issues/2444)) ([219238f](https://github.com/engram-app/Engram/commit/219238f58d8ef5c953ab00101b57f6fbee0397e3))

## [0.72.6](https://github.com/engram-app/Engram/compare/0.72.5...0.72.6) (2026-11-05)


### Bug Fixes

* **ci:** redact runner jitconfig in diagnostics ([#2428](https://github.com/engram-app/Engram/issues/2428)) ([f7038f7](https://github.com/engram-app/Engram/commit/f7038f7934d2e22c20600bbf81e21ca4e3ece023))
* **test:** reset rebuild gate state per sync test ([#2440](https://github.com/engram-app/Engram/issues/2440)) ([902ad9b](https://github.com/engram-app/Engram/commit/902ad9bd1581a84bc96e0af57f547e72ea304631))


### Performance Improvements

* **db:** cut cold notes reads behind RDS swap spikes ([#2438](https://github.com/engram-app/Engram/issues/2438)) ([653cd46](https://github.com/engram-app/Engram/commit/653cd469c3c6822d6e09b6c2a6eb53aa67d47e57))

## [0.72.5](https://github.com/engram-app/Engram/compare/0.72.4...0.72.5) (2026-11-05)


### Performance Improvements

* **notes:** R8 N+1, drop the note body copy trigger ([#2416](https://github.com/engram-app/Engram/issues/2416)) ([7721e68](https://github.com/engram-app/Engram/commit/7721e6860fd9cce743488ee55e2db542fe1dd161))

## [0.72.4](https://github.com/engram-app/Engram/compare/0.72.3...0.72.4) (2026-11-04)


### Performance Improvements

* **folders:** stamp folder_ref, drain instead of nightly walk ([#2423](https://github.com/engram-app/Engram/issues/2423)) ([e0fb5d4](https://github.com/engram-app/Engram/commit/e0fb5d475aeffe0ba832736085a12e2cdcfbf811))
* **notes:** R7 live-vault index, pkey id probes, due index ([#2407](https://github.com/engram-app/Engram/issues/2407)) ([76bc78b](https://github.com/engram-app/Engram/commit/76bc78b7566570237418a1d168c8ea7a31e6a16a))
* **oban:** root fixes for oban_jobs bloat, unique scans, stuck jobs ([#2424](https://github.com/engram-app/Engram/issues/2424)) ([efff4e3](https://github.com/engram-app/Engram/commit/efff4e3770a264894be18b2099c5b2ec07080e04))

## [0.72.3](https://github.com/engram-app/Engram/compare/0.72.2...0.72.3) (2026-11-03)


### Performance Improvements

* cheap daily re-verify + pkey id windows ([#2403](https://github.com/engram-app/Engram/issues/2403)) ([766f19b](https://github.com/engram-app/Engram/commit/766f19bb35e1bd8a2d054d21ff294c9c481cb517))
* drift-proof bookkeeping, bounded maintenance jobs ([#2410](https://github.com/engram-app/Engram/issues/2410)) ([6632512](https://github.com/engram-app/Engram/commit/6632512a2d8ca7aa29df22e0b3d19c26e76c2128))

## [0.72.2](https://github.com/engram-app/Engram/compare/0.72.1...0.72.2) (2026-11-03)


### Bug Fixes

* **index:** off is the steady state after the v5 pass ([#2387](https://github.com/engram-app/Engram/issues/2387)) ([228e5ba](https://github.com/engram-app/Engram/commit/228e5bacec3e1a5e5123b43c5e13b766fa796043))
* **rebuild:** hold gated jobs instead of snoozing ([#2380](https://github.com/engram-app/Engram/issues/2380)) ([c26144a](https://github.com/engram-app/Engram/commit/c26144a2e8dfb454355f86bb1f00b08c2663f950))


### Performance Improvements

* notes key lookups, index-only manifest and usage sum ([#2405](https://github.com/engram-app/Engram/issues/2405)) ([1ff78b6](https://github.com/engram-app/Engram/commit/1ff78b644c78b0e15356bad80adbd0852b6ebb69))
* **notes:** R8 N, app writes note_bodies, locked reads from it ([#2400](https://github.com/engram-app/Engram/issues/2400)) ([34739c4](https://github.com/engram-app/Engram/commit/34739c45265efdabffa1fd96ac10e61bcf45dbda))
* **promex:** poll only pending Oban jobs ([#2384](https://github.com/engram-app/Engram/issues/2384)) ([83872b6](https://github.com/engram-app/Engram/commit/83872b6c4e2f9590b652ca6d47a247de5bc83f8c))

## [0.72.1](https://github.com/engram-app/Engram/compare/0.72.0...0.72.1) (2026-11-03)


### Bug Fixes

* **e2e:** reap stale staging Clerk test users ([#2383](https://github.com/engram-app/Engram/issues/2383)) ([996711c](https://github.com/engram-app/Engram/commit/996711c886f108f1b1ef769bb12b89d7a0b3a38a))
* **native:** bump zstd and pulldown-cmark advisories ([#2386](https://github.com/engram-app/Engram/issues/2386)) ([7d2e005](https://github.com/engram-app/Engram/commit/7d2e00531eb56224068a95b1c1605a7572840894))
* **notes:** queue NoteCommitted on bare/move, stop relocate data loss ([#2374](https://github.com/engram-app/Engram/issues/2374)) ([b505807](https://github.com/engram-app/Engram/commit/b5058077ebcdbd215253653e0ec1bfe32c160be6))

## [0.72.0](https://github.com/engram-app/Engram/compare/0.71.0...0.72.0) (2026-11-02)


### Features

* **onboarding:** log refusal context and gate opening ([#2355](https://github.com/engram-app/Engram/issues/2355)) ([91ab895](https://github.com/engram-app/Engram/commit/91ab895c5b85579f6de8f5f55626658291d65919))


### Bug Fixes

* **config:** refuse SaaS boot with blank PADDLE_API_KEY ([#2372](https://github.com/engram-app/Engram/issues/2372)) ([2a79b39](https://github.com/engram-app/Engram/commit/2a79b3907bc07f33d52057046a76f11682d47ece))

## [0.71.0](https://github.com/engram-app/Engram/compare/0.70.0...0.71.0) (2026-11-01)


### Features

* **logs:** store warn+ client logs, cap 500/10m ([#2369](https://github.com/engram-app/Engram/issues/2369)) ([1472169](https://github.com/engram-app/Engram/commit/147216902a2e54c05a27671c9d71ab7340744e3d))


### Bug Fixes

* **attachments:** own-write retry is not a 409 ([#2366](https://github.com/engram-app/Engram/issues/2366)) ([1769c44](https://github.com/engram-app/Engram/commit/1769c44834ba35b1e8cfd3fd4578d3d5e11d5ff5))
* **repo:** recycle pg connections after 6h ([#2367](https://github.com/engram-app/Engram/issues/2367)) ([1fc7599](https://github.com/engram-app/Engram/commit/1fc7599caa3bd6e0645ed0a37e98f346e9a0435f))

## [0.70.0](https://github.com/engram-app/Engram/compare/0.69.0...0.70.0) (2026-10-31)


### Features

* **db:** folders table, folder_ref_id, trigger and backfill (expand) ([#2329](https://github.com/engram-app/Engram/issues/2329)) ([55aeef0](https://github.com/engram-app/Engram/commit/55aeef0bdf3b3a8f9a9079ac0bf4b037b5a0d66a))
* **embed:** voyage-4-nano via Ollama for staging ([#2314](https://github.com/engram-app/Engram/issues/2314)) ([e83b6f3](https://github.com/engram-app/Engram/commit/e83b6f31e5845ed81bd934e4c020e5480ca0831a))
* **folders:** writers and readers use the folders table (dual-write), fix [#2339](https://github.com/engram-app/Engram/issues/2339) deadlock ([#2341](https://github.com/engram-app/Engram/issues/2341)) ([5bf318f](https://github.com/engram-app/Engram/commit/5bf318f30f5804ae33d26fd9215a809443c03654))
* payload v6 reader half (version stamp, builder, folder filter by row id) ([#2346](https://github.com/engram-app/Engram/issues/2346)) ([72484ad](https://github.com/engram-app/Engram/commit/72484ad181a93bda79d924e8cca758afb2903d4e))


### Bug Fixes

* **attachments:** honor base_hash on upload ([#2344](https://github.com/engram-app/Engram/issues/2344)) ([2921d76](https://github.com/engram-app/Engram/commit/2921d763bfadb5468c55b93664787690b94eba5f))
* **crdt:** unroomed STEP2 never starts a room ([#2325](https://github.com/engram-app/Engram/issues/2325)) ([297f4cb](https://github.com/engram-app/Engram/commit/297f4cb5784fcee02fa0540c0b7026373356feec))
* **indexing:** stamp keyword version on unmatched resparse ([#2343](https://github.com/engram-app/Engram/issues/2343)) ([649ec3c](https://github.com/engram-app/Engram/commit/649ec3c6305b90446e4ca6b057783e495447cf9f))
* **mcp:** search delay hint in structuredContent ([#2342](https://github.com/engram-app/Engram/issues/2342)) ([88e2790](https://github.com/engram-app/Engram/commit/88e279017b0c55b6a9b9ab474b8353c9d537f8ba))
* **rebuild:** back off gated maintenance jobs ([#2330](https://github.com/engram-app/Engram/issues/2330)) ([76d664d](https://github.com/engram-app/Engram/commit/76d664dc2e2b8e846d6ebaa46cb091afd830f9e8))
* **sync:** queue vault writes outside the DB pool ([#2356](https://github.com/engram-app/Engram/issues/2356)) ([3c8b723](https://github.com/engram-app/Engram/commit/3c8b7237cf057921b267ba437ea6708f2d8d77d1))
* **sync:** vault lock discipline (batch caps, gates, slow work out of txns) ([#2360](https://github.com/engram-app/Engram/issues/2360)) ([d52c84a](https://github.com/engram-app/Engram/commit/d52c84aa93f7a265c5b6d75aeca30e98ce7565a8))
* **web:** honor 429 retry-after, busy crdt_delete ([#2359](https://github.com/engram-app/Engram/issues/2359)) ([e89f486](https://github.com/engram-app/Engram/commit/e89f486dc18ddff2a4859f107bbd3aa3cc0c2ed1))


### Performance Improvements

* bound the per-item fan-out (folder delete/rename/restore, cron backfills) ([#2327](https://github.com/engram-app/Engram/issues/2327)) ([4dacc53](https://github.com/engram-app/Engram/commit/4dacc531110bf9df95d12c97e87439518d218939))
* faster sync manifest, vault tree and bootstrap reads ([#2349](https://github.com/engram-app/Engram/issues/2349)) ([dc44043](https://github.com/engram-app/Engram/commit/dc44043210e97e06dd07b67db0480cb0ae3ff4f3))
* **indexing:** event-driven queue, 3h backstop sweep ([#2350](https://github.com/engram-app/Engram/issues/2350)) ([5d63958](https://github.com/engram-app/Engram/commit/5d639587175f895b377858352350a5f9dc74146a))
* shared pager and bounded folder, attachment and quiescence reads ([#2328](https://github.com/engram-app/Engram/issues/2328)) ([14e85c4](https://github.com/engram-app/Engram/commit/14e85c4505626b4d7b3014462fcca9bbb9f61542))

## [0.69.0](https://github.com/engram-app/Engram/compare/0.68.0...0.69.0) (2026-10-29)


### Features

* **dev:** boot mix phx.server with no env file ([#2309](https://github.com/engram-app/Engram/issues/2309)) ([dedf028](https://github.com/engram-app/Engram/commit/dedf0289075b2337ea1bc2c3f836d4e56ed8235d))
* **mcp:** index MCP writes within seconds ([#2303](https://github.com/engram-app/Engram/issues/2303)) ([58beb67](https://github.com/engram-app/Engram/commit/58beb67dc4d8a7b86da28673961e0147f61069a6))
* **search:** drop phrase-pair dims, check quoted phrases at query time ([#2281](https://github.com/engram-app/Engram/issues/2281)) ([94a24b8](https://github.com/engram-app/Engram/commit/94a24b834151e312eacec02d281378d1dc9a1693))


### Bug Fixes

* **billing:** recover Paddle subscription insert race ([#2317](https://github.com/engram-app/Engram/issues/2317)) ([73b5c55](https://github.com/engram-app/Engram/commit/73b5c55f9373c5c1214e02643257fb5cd44df560))
* **billing:** verify checkout user binding server-side ([#2316](https://github.com/engram-app/Engram/issues/2316)) ([13bada6](https://github.com/engram-app/Engram/commit/13bada6fc6138a0debe76ad935a904c92570c600))
* boot keyword_refresh default from KEYWORD_REFRESH ([#2322](https://github.com/engram-app/Engram/issues/2322)) ([3bc97c9](https://github.com/engram-app/Engram/commit/3bc97c95df4dc71a5f92d37459f7030976ae3f02))
* bound the index room tail and page its replay ([#2308](https://github.com/engram-app/Engram/issues/2308)) ([be1f665](https://github.com/engram-app/Engram/commit/be1f66559a06609fe0cefad4050859bf3e12d3a1))
* drop webhook duplicate check, 403 account_conflict ([#2323](https://github.com/engram-app/Engram/issues/2323)) ([97593fa](https://github.com/engram-app/Engram/commit/97593fab339dc95b22020bb75b2d7c11bccffb4c))
* **indexing:** pace keyword rewrite on Qdrant gate ([#2313](https://github.com/engram-app/Engram/issues/2313)) ([b10bb42](https://github.com/engram-app/Engram/commit/b10bb4253050c788a6f7a8b07b54b8027de6cd78))
* **indexing:** resparse tries every plan model ([#2320](https://github.com/engram-app/Engram/issues/2320)) ([94a76d5](https://github.com/engram-app/Engram/commit/94a76d501b9cf77c9f890433f2c50460611c3a58))

## [0.68.0](https://github.com/engram-app/Engram/compare/0.67.0...0.68.0) (2026-10-28)


### Features

* **analytics:** run the origin backfill as a data migration ([#2290](https://github.com/engram-app/Engram/issues/2290)) ([cb4bcd2](https://github.com/engram-app/Engram/commit/cb4bcd265882e162cb5304395a3dbfdd9c85388c))


### Bug Fixes

* **auth:** stop user.created deleting the user's own row ([#2302](https://github.com/engram-app/Engram/issues/2302)) ([17a2c58](https://github.com/engram-app/Engram/commit/17a2c5804f16c7bde7bb04be828d2741cda0d98f))
* background queries bound rows read, not returned ([#2280](https://github.com/engram-app/Engram/issues/2280)) ([e29e1aa](https://github.com/engram-app/Engram/commit/e29e1aa5314c7e087f12d8bedd754618441c0c43))

## [0.67.0](https://github.com/engram-app/Engram/compare/0.66.1...0.67.0) (2026-10-28)


### Features

* **analytics:** add missing funnel events ([#2284](https://github.com/engram-app/Engram/issues/2284)) ([92f9d34](https://github.com/engram-app/Engram/commit/92f9d348910d2f77741f9969071273bbda143b76))


### Bug Fixes

* **analytics:** resolve country, language, device_type from Clerk ([#2283](https://github.com/engram-app/Engram/issues/2283)) ([ffcfb30](https://github.com/engram-app/Engram/commit/ffcfb30c14793ed275a49dbbbd56db6929db0d48))
* **e2e:** stop Clerk user leak, add quota preflight ([#2285](https://github.com/engram-app/Engram/issues/2285)) ([4093905](https://github.com/engram-app/Engram/commit/409390505a97dc9b87b81449a5cde027207caf84))

## [0.66.1](https://github.com/engram-app/Engram/compare/0.66.0...0.66.1) (2026-10-28)


### Bug Fixes

* **data-migrations:** keep the note_index_state pass under the query timeout ([#2278](https://github.com/engram-app/Engram/issues/2278)) ([09226d6](https://github.com/engram-app/Engram/commit/09226d6952bfdf31f2464c732e1616b14fb5b5da))

## [0.66.0](https://github.com/engram-app/Engram/compare/0.65.2...0.66.0) (2026-10-27)


### Features

* **i18n:** translate new web-app and email strings ([#2272](https://github.com/engram-app/Engram/issues/2272)) ([06090ab](https://github.com/engram-app/Engram/commit/06090ab12870b26a01b5560870b8928253aaa9d5))
* **metrics:** count crdt_create genesis replies ([#2247](https://github.com/engram-app/Engram/issues/2247)) ([e9e884b](https://github.com/engram-app/Engram/commit/e9e884ba771b8d0f9df0f130de434e03a1c1b8ed))
* **metrics:** Voyage embed cost labels and reuse ratio ([#2260](https://github.com/engram-app/Engram/issues/2260)) ([6b3f8ec](https://github.com/engram-app/Engram/commit/6b3f8ec9cdd57988baf577a6cff21a5ff796bd91))
* safer delete phase 1 (undoable MCP deletes) ([#2233](https://github.com/engram-app/Engram/issues/2233)) ([c43d3b6](https://github.com/engram-app/Engram/commit/c43d3b67136114ccc83e776e2a9aee1148157387))


### Bug Fixes

* instant, unblocked sign-out ([#2267](https://github.com/engram-app/Engram/issues/2267)) ([057dd8f](https://github.com/engram-app/Engram/commit/057dd8fa6b14e75ff6604e2b9159f1486f3535ac))
* make v5 plan limits static defaults, drop budget flag ([#2262](https://github.com/engram-app/Engram/issues/2262)) ([97f0f51](https://github.com/engram-app/Engram/commit/97f0f51462b968dffa1ab72231490aa1c56d621b))
* **observability:** tag Voyage tokens metric with model ([#2259](https://github.com/engram-app/Engram/issues/2259)) ([02a0bf2](https://github.com/engram-app/Engram/commit/02a0bf29078976852cd285f26f489f058cf27b9c))
* **qdrant:** overwrite payload via POST routes, not slow PUT ([#2261](https://github.com/engram-app/Engram/issues/2261)) ([3d08eab](https://github.com/engram-app/Engram/commit/3d08eab9f615993b11d01c85b45dd9dee6158df0))
* **qdrant:** size disk reserve by one capped segment ([#2249](https://github.com/engram-app/Engram/issues/2249)) ([b114f9e](https://github.com/engram-app/Engram/commit/b114f9ebc0c9dd8c5c672059d2547a808ca8e003))
* serve current note text, guard write_note ([#2251](https://github.com/engram-app/Engram/issues/2251)) ([39d3493](https://github.com/engram-app/Engram/commit/39d349362e6ab10f3c1c9e339faae747811fc286))
* **web:** iOS keyboard toolbar, autofill and zoom ([#2254](https://github.com/engram-app/Engram/issues/2254)) ([8777331](https://github.com/engram-app/Engram/commit/87773311f117e466061be8cc43896125a03670fe))


### Performance Improvements

* **db:** note_bodies reads, changed-chunk writes and per-note index state ([#2208](https://github.com/engram-app/Engram/issues/2208)) ([3b93f86](https://github.com/engram-app/Engram/commit/3b93f86fb441ef3d7ef6a0d4b32b1c8471ef17f6))

## [0.65.2](https://github.com/engram-app/Engram/compare/0.65.1...0.65.2) (2026-10-25)


### Bug Fixes

* 0.60.3 DEK timeout herd, folds leak, empty-bucket wake ([#2123](https://github.com/engram-app/Engram/issues/2123)) ([078d730](https://github.com/engram-app/Engram/commit/078d730fdd8033652d1298b998d5d0bdac41afdf))

## [0.65.1](https://github.com/engram-app/Engram/compare/0.65.0...0.65.1) (2026-10-25)


### Bug Fixes

* **auth:** grant refresh leeway only to rotations ([#2234](https://github.com/engram-app/Engram/issues/2234)) ([b181a5d](https://github.com/engram-app/Engram/commit/b181a5d4995fc5deb01029a7a6e072da4c32a0ce))


### Performance Improvements

* speed-audit fixes (release coalescing, body-read span, reuse log) ([#2209](https://github.com/engram-app/Engram/issues/2209)) ([3967d1c](https://github.com/engram-app/Engram/commit/3967d1c27d78442cc2fb2a1ea3bd3d8d05223558))

## [0.65.0](https://github.com/engram-app/Engram/compare/0.64.0...0.65.0) (2026-10-25)


### Features

* **crdt:** read-only rival-lineage audit; drop web flatten ([#2113](https://github.com/engram-app/Engram/issues/2113)) ([ceb8a02](https://github.com/engram-app/Engram/commit/ceb8a0223c3314d6e2dc721e939ac3b567c68c11))


### Bug Fixes

* **qdrant:** cap new segments at 128 MB, create-only ([#2229](https://github.com/engram-app/Engram/issues/2229)) ([b335bc5](https://github.com/engram-app/Engram/commit/b335bc54120802a1f4b21a61ca9a23ce1d34bc9e))

## [0.64.0](https://github.com/engram-app/Engram/compare/0.63.2...0.64.0) (2026-10-25)


### Features

* **legal:** terms 2026-10-24 with a Refunds section ([#2222](https://github.com/engram-app/Engram/issues/2222)) ([565cb3a](https://github.com/engram-app/Engram/commit/565cb3abb84232e6b4f5bae1f2bf862ddf718b0b))


### Bug Fixes

* **billing:** wallet stall, webhook reliability, Paddle conformance ([#2221](https://github.com/engram-app/Engram/issues/2221)) ([080baa1](https://github.com/engram-app/Engram/commit/080baa17bc9d1caa89bab129b1472d5e6709f232))
* **i18n:** reject added currency signs ([#2217](https://github.com/engram-app/Engram/issues/2217)) ([2661a8e](https://github.com/engram-app/Engram/commit/2661a8e4a5566104f0c76c174ced49991168caa3))

## [0.63.2](https://github.com/engram-app/Engram/compare/0.63.1...0.63.2) (2026-10-25)


### Bug Fixes

* **accounts:** account delete never waits on Qdrant ([#2188](https://github.com/engram-app/Engram/issues/2188)) ([ad73780](https://github.com/engram-app/Engram/commit/ad7378039eb119601ccaae169910b2d9fbf4dc7a))
* **attachments:** blob lifecycle, chunked folder ops ([#2160](https://github.com/engram-app/Engram/issues/2160)) ([bbe0f83](https://github.com/engram-app/Engram/commit/bbe0f83a56091484f74b4ad385f73914aeecbf61))
* **billing:** capture a reason for every cancel ([#2174](https://github.com/engram-app/Engram/issues/2174)) ([b5fb37f](https://github.com/engram-app/Engram/commit/b5fb37f140c8404871ac4a81e991708e6be37723))
* **billing:** hide wallets on in-app checkouts ([#2202](https://github.com/engram-app/Engram/issues/2202)) ([735cdeb](https://github.com/engram-app/Engram/commit/735cdeb31731dad0234501b6471cd3086ac44dff))
* blob GC re-checks live keys under lock ([#2181](https://github.com/engram-app/Engram/issues/2181)) ([4652c97](https://github.com/engram-app/Engram/commit/4652c97a8e7cf12ed18472a5c92f638a77e987cc))
* **folders:** per-user rate limit on POST /api/folders ([#2162](https://github.com/engram-app/Engram/issues/2162)) ([80a060a](https://github.com/engram-app/Engram/commit/80a060a3a3fa97645bf0b48a7cdfee9a73d5bf16))
* **index:** chunk stale-claim releases at 2,000 ([#2170](https://github.com/engram-app/Engram/issues/2170)) ([f4d019c](https://github.com/engram-app/Engram/commit/f4d019c5be8ab5cc4862bbf5aa440188fe9c80e0))
* **indexing:** rebuild chunks when the index version is behind ([#2216](https://github.com/engram-app/Engram/issues/2216)) ([f2d4df1](https://github.com/engram-app/Engram/commit/f2d4df15f2b36a021413ae73c48db40658cd4807))
* isolate every inactivity sweep, count it ([#2192](https://github.com/engram-app/Engram/issues/2192)) ([958adb7](https://github.com/engram-app/Engram/commit/958adb733f1858b6d050e2179b7185b4127dab5d))
* **mcp:** feedback bundle (frontmatter, error codes, links, plugin floor, no-vault copy, bloat alert) ([#2175](https://github.com/engram-app/Engram/issues/2175)) ([1546a2f](https://github.com/engram-app/Engram/commit/1546a2f3dec2e184cad65dea8b09d10964f62810))
* **oauth:** MCP OAuth hardening after the 10-24 triage ([#2185](https://github.com/engram-app/Engram/issues/2185)) ([76700f7](https://github.com/engram-app/Engram/commit/76700f76e9b188fcf8f928bce5c38b435ebf5c09))
* **qdrant:** gate legacy indexes, layout-aware tenant filters ([#2200](https://github.com/engram-app/Engram/issues/2200)) ([d25603b](https://github.com/engram-app/Engram/commit/d25603ba311f25e613fbc8f9b4f23525c1116aca))
* **test:** hold checkpoint in failed-append ack test ([#2167](https://github.com/engram-app/Engram/issues/2167)) ([52c2897](https://github.com/engram-app/Engram/commit/52c28974ce3d9fbd03f2c9f6e9b505046734852c)), closes [#2166](https://github.com/engram-app/Engram/issues/2166)

## [0.63.1](https://github.com/engram-app/Engram/compare/0.63.0...0.63.1) (2026-10-24)


### Bug Fixes

* batch stale index-claim releases per run ([#2164](https://github.com/engram-app/Engram/issues/2164)) ([085415a](https://github.com/engram-app/Engram/commit/085415a136446ce94ad1839051eaf3d7b104dae8))

## [0.63.0](https://github.com/engram-app/Engram/compare/0.62.0...0.63.0) (2026-10-24)


### Features

* **index:** note points cap flag for the v5 pass ([#2155](https://github.com/engram-app/Engram/issues/2155)) ([1e8948b](https://github.com/engram-app/Engram/commit/1e8948b3aaac7772d4da6ac5aa6f6eec70bf9587))


### Bug Fixes

* **billing:** Apple Pay domain file, /pay link, checkout stall signals ([#2154](https://github.com/engram-app/Engram/issues/2154)) ([640b075](https://github.com/engram-app/Engram/commit/640b0750f1ae4e9d667a49274c0d249aa2773358))

## [0.62.0](https://github.com/engram-app/Engram/compare/0.61.0...0.62.0) (2026-10-22)


### Features

* runtime levers for the v5 rollout ([#2149](https://github.com/engram-app/Engram/issues/2149)) ([dc8f124](https://github.com/engram-app/Engram/commit/dc8f12434198b3aee41c68ad48f3c59688049d33))
* **search:** phrase pairs for quoted queries ([#2147](https://github.com/engram-app/Engram/issues/2147)) ([1f0c630](https://github.com/engram-app/Engram/commit/1f0c630f726aec790452cc59ab719ab659d41ee5))


### Bug Fixes

* **chunker:** cap breadcrumbs at member text ([#2151](https://github.com/engram-app/Engram/issues/2151)) ([9eb4d09](https://github.com/engram-app/Engram/commit/9eb4d09578ce8709b83ffd2108d22507b5dec337))
* **indexing:** pack floor points by body bytes ([#2150](https://github.com/engram-app/Engram/issues/2150)) ([563958b](https://github.com/engram-app/Engram/commit/563958bda1d31b84a90877d5721698c15b9e6eae))
* **metrics:** zero-init the rebuild counters ([#2145](https://github.com/engram-app/Engram/issues/2145)) ([edcbf90](https://github.com/engram-app/Engram/commit/edcbf90d7f30c2fe36f02205358b7fbe1f4ee719))
* **rebuild:** resume a halted pass at once ([#2153](https://github.com/engram-app/Engram/issues/2153)) ([2494c3d](https://github.com/engram-app/Engram/commit/2494c3da67ab06de5f63521012768eb96b074b84))

## [0.61.0](https://github.com/engram-app/Engram/compare/0.60.2...0.61.0) (2026-10-22)


### Features

* **indexing:** chunker v5 (one-time rebuild) ([#2067](https://github.com/engram-app/Engram/issues/2067)) ([8473bd9](https://github.com/engram-app/Engram/commit/8473bd9fdc7fa1f1600cdc084303cbdb550b5669))
* **indexing:** stamp chunker v5 ([#2142](https://github.com/engram-app/Engram/issues/2142)) ([e616f73](https://github.com/engram-app/Engram/commit/e616f73b6b45cc961f4469682b62139038a30837))
* sync any non-executable attachment and large files ([#2075](https://github.com/engram-app/Engram/issues/2075)) ([ba0299e](https://github.com/engram-app/Engram/commit/ba0299e4235f3b4a64965ca4d0d602e1222d3329))


### Bug Fixes

* **e2e:** restore real vault after simulated switch ([#2135](https://github.com/engram-app/Engram/issues/2135)) ([60cbac7](https://github.com/engram-app/Engram/commit/60cbac7c9f603617ed8a976d544b3c6610b1d35d))
* **indexing:** reconcile read filters indexed keys ([#2140](https://github.com/engram-app/Engram/issues/2140)) ([85f7045](https://github.com/engram-app/Engram/commit/85f704560bc2bb94d4529f1f903d70b3fe543dd7))
* **mcp:** hide v5-only fields until filters work ([#2144](https://github.com/engram-app/Engram/issues/2144)) ([26279a0](https://github.com/engram-app/Engram/commit/26279a0b41f47b30637e456dab2a40636305f285))
* **release:** serialize boot migrators with an advisory lock ([#2129](https://github.com/engram-app/Engram/issues/2129)) ([dd7eb0e](https://github.com/engram-app/Engram/commit/dd7eb0e2ffe3a02c13f803092537518df2e79eca))
* **search:** v5 layout implies chunk text read ([#2143](https://github.com/engram-app/Engram/issues/2143)) ([dcafb4c](https://github.com/engram-app/Engram/commit/dcafb4c868ac47aa5082897950764c5aa791791c))

## [0.60.2](https://github.com/engram-app/Engram/compare/0.60.1...0.60.2) (2026-10-21)


### Bug Fixes

* **crdt:** remove the checkpoint flatten (rival lineage) ([#2118](https://github.com/engram-app/Engram/issues/2118)) ([4a1197e](https://github.com/engram-app/Engram/commit/4a1197e5b9c053121b9502e699980ea8df7eb257))
* **notes:** live-first folder marker lookup ([#2122](https://github.com/engram-app/Engram/issues/2122)) ([4ee786b](https://github.com/engram-app/Engram/commit/4ee786ba04afcef462238f95fa313c58ed5131a1))

## [0.60.1](https://github.com/engram-app/Engram/compare/0.60.0...0.60.1) (2026-10-21)


### Bug Fixes

* 0.60.1 deploy safety (migration locks, boot session, ctime) ([#2117](https://github.com/engram-app/Engram/issues/2117)) ([f84b879](https://github.com/engram-app/Engram/commit/f84b879fb981ee25818ba12531e2d4aaec11212b))

## [0.60.0](https://github.com/engram-app/Engram/compare/0.59.0...0.60.0) (2026-10-21)


### Features

* **notes:** accept and store client file ctime ([#2082](https://github.com/engram-app/Engram/issues/2082)) ([789dd51](https://github.com/engram-app/Engram/commit/789dd51cfdb914107347cdaa385373677af3379a))


### Bug Fixes

* **ci:** skip e2e test steps on cancel so teardown runs ([#2099](https://github.com/engram-app/Engram/issues/2099)) ([dcf5a28](https://github.com/engram-app/Engram/commit/dcf5a2887cd25dbcebe35e0f7cc6e944e342b935))
* **crypto:** single-flight DEK unwraps per node ([#2107](https://github.com/engram-app/Engram/issues/2107)) ([19728b0](https://github.com/engram-app/Engram/commit/19728b0c665b3c2d4a932f086e96d04bad13c819))
* DEK rotation filter rewrite, Free 6M embed bucket, fixed PromEx buckets ([#2101](https://github.com/engram-app/Engram/issues/2101)) ([e53b205](https://github.com/engram-app/Engram/commit/e53b2056aaffbcb06f6aa956e8ae49d93fa51773))


### Performance Improvements

* **links:** stop storing resolved targets, batch MCP links ([#2051](https://github.com/engram-app/Engram/issues/2051)) ([09e2a3e](https://github.com/engram-app/Engram/commit/09e2a3e9420b84e0907c2a737bdb5ff1f5ea9b2b))

## [0.59.0](https://github.com/engram-app/Engram/compare/0.58.1...0.59.0) (2026-10-21)


### Features

* **analytics:** funnel tracking and customer insights ([#2027](https://github.com/engram-app/Engram/issues/2027)) ([94053d4](https://github.com/engram-app/Engram/commit/94053d4be1425e7b8c69f964243e52c6de01d356))


### Bug Fixes

* **ci:** fetch the plugin through the runner git cache ([#2074](https://github.com/engram-app/Engram/issues/2074)) ([08864d2](https://github.com/engram-app/Engram/commit/08864d231714336efb6b830b7fa45e165d6d68a0))
* **e2e:** quiescence ignores checkpoints held by a live room ([#2096](https://github.com/engram-app/Engram/issues/2096)) ([973190f](https://github.com/engram-app/Engram/commit/973190f966c611810bd5610a818b66fdef501b9f))
* **frontend:** keep the operator page off initial JS ([#2080](https://github.com/engram-app/Engram/issues/2080)) ([e864e22](https://github.com/engram-app/Engram/commit/e864e22ea39f1fd8b9eee39fa0b62a236390bb86))


### Performance Improvements

* **db:** scale wave 1 - Oban off web, index fixes, retention, timeouts ([#2088](https://github.com/engram-app/Engram/issues/2088)) ([485c722](https://github.com/engram-app/Engram/commit/485c72206f94724c20a8854e1164ec7b4ec5a40a))

## [0.58.1](https://github.com/engram-app/Engram/compare/0.58.0...0.58.1) (2026-10-20)


### Bug Fixes

* **ci:** run every CI Postgres on tmpfs ([#2071](https://github.com/engram-app/Engram/issues/2071)) ([15078e4](https://github.com/engram-app/Engram/commit/15078e437fcee4916d414c945a25dcb64f8b9d9d))
* **logs:** GET /api/logs since no longer drops same-second rows ([#2072](https://github.com/engram-app/Engram/issues/2072)) ([6c3a44e](https://github.com/engram-app/Engram/commit/6c3a44e60830e9c94883d2d04c8bfdc265de821f))
* root-cause the week's Sentry errors and alert noise ([#2073](https://github.com/engram-app/Engram/issues/2073)) ([ccf8dcc](https://github.com/engram-app/Engram/commit/ccf8dcc6006d0527a10e1920234dd339fba194c8))
* **search:** no-rebuild hardening before chunker v5 ([#2066](https://github.com/engram-app/Engram/issues/2066)) ([68c73fd](https://github.com/engram-app/Engram/commit/68c73fd27ba498d22dcc95d4ec390fcf6c9f84c0))


### Performance Improvements

* **e2e:** replace fixed sleeps with quiescence barrier ([#2052](https://github.com/engram-app/Engram/issues/2052)) ([ceba394](https://github.com/engram-app/Engram/commit/ceba39407ebd244ba45dfe55c54eac12e913ff5b))

## [0.58.0](https://github.com/engram-app/Engram/compare/0.57.0...0.58.0) (2026-10-20)


### Features

* **onboarding:** connect-flow UX pass (link, consent, first vault) ([#2009](https://github.com/engram-app/Engram/issues/2009)) ([d499395](https://github.com/engram-app/Engram/commit/d499395e8d5614b39e12ad3940fcb120d463b86d))
* **qdrant:** /quotas on 1.19 and 507 as backpressure (upgrade prerequisite) ([#2059](https://github.com/engram-app/Engram/issues/2059)) ([7a2445d](https://github.com/engram-app/Engram/commit/7a2445d625d491c22558acc0d95992b0c2a58f6e))


### Bug Fixes

* fail fast on the account-delete Qdrant drop ([#2022](https://github.com/engram-app/Engram/issues/2022)) ([a5a8807](https://github.com/engram-app/Engram/commit/a5a88071ff8573527a4e8dc176a987ee0cec4e14))
* **oauth:** hand consent straight back to the client ([#2061](https://github.com/engram-app/Engram/issues/2061)) ([061f574](https://github.com/engram-app/Engram/commit/061f57405f8a5faf4f0d03a490b4b9f6eb64b250))

## [0.57.0](https://github.com/engram-app/Engram/compare/0.56.0...0.57.0) (2026-10-19)


### Features

* **indexing:** embed less, keep it keyword-searchable ([#2041](https://github.com/engram-app/Engram/issues/2041)) ([8da3a0b](https://github.com/engram-app/Engram/commit/8da3a0b2f399717c8baa155d24637de1e9e46a0a))


### Bug Fixes

* cut prod alert noise at the source ([#2048](https://github.com/engram-app/Engram/issues/2048)) ([7a5ff89](https://github.com/engram-app/Engram/commit/7a5ff899091115d9d2179b0c393471a5408190f4))
* false-red CI, and seed new notes atomically ([#1409](https://github.com/engram-app/Engram/issues/1409)) ([#2043](https://github.com/engram-app/Engram/issues/2043)) ([28c406e](https://github.com/engram-app/Engram/commit/28c406eb3c1a8bee736a761c1c506356332cf1c6))
* **indexing:** hold chunker at v3 until the bundled re-chunk ([#2057](https://github.com/engram-app/Engram/issues/2057)) ([986356f](https://github.com/engram-app/Engram/commit/986356f76e7ae318aad138baed934f342aab9ebf))
* **qdrant:** publish live gauges from every node ([#2053](https://github.com/engram-app/Engram/issues/2053)) ([1343632](https://github.com/engram-app/Engram/commit/1343632c304c602ed8a2c0141c9ed6607fa9e3bc))


### Performance Improvements

* **links:** resolve link targets on read, drop rebind fan-out ([#2030](https://github.com/engram-app/Engram/issues/2030)) ([5f88ae1](https://github.com/engram-app/Engram/commit/5f88ae16bc1bf430227ff09dc271c6722a9ae29f))

## [0.56.0](https://github.com/engram-app/Engram/compare/0.55.0...0.56.0) (2026-10-19)


### Features

* **qdrant:** self-tuning write limits, on-disk storage, backpressure ([#2029](https://github.com/engram-app/Engram/issues/2029)) ([d3a5e92](https://github.com/engram-app/Engram/commit/d3a5e92be61d3155f8bf1142763c12683a867dcc))


### Bug Fixes

* **ci:** release gate reuses a green e2e run ([#2038](https://github.com/engram-app/Engram/issues/2038)) ([b9100f5](https://github.com/engram-app/Engram/commit/b9100f5e47aa00812f63569a90ab3b3cd9e298e3))
* **folders:** bulk-upsert folder batch markers ([#2036](https://github.com/engram-app/Engram/issues/2036)) ([a747545](https://github.com/engram-app/Engram/commit/a7475458bed61ae22cae0e2c50a52236c4997794))
* **indexing:** batch chunk inserts under the Postgres parameter cap ([#2045](https://github.com/engram-app/Engram/issues/2045)) ([7f9b3bb](https://github.com/engram-app/Engram/commit/7f9b3bb1704baa6dfeb1162fa6b61471c0e34fa4))
* **indexing:** forward-compatible version stamps, skip no-op payload rewrites ([#2044](https://github.com/engram-app/Engram/issues/2044)) ([1603408](https://github.com/engram-app/Engram/commit/1603408dc1159b274b6d316f2a69320074f380a6))


### Performance Improvements

* **embed:** decode Voyage vectors with the shared NIF ([#2042](https://github.com/engram-app/Engram/issues/2042)) ([985015b](https://github.com/engram-app/Engram/commit/985015bc5735cdcb156c740e8a0b0130c50649b3))

## [0.55.0](https://github.com/engram-app/Engram/compare/0.54.0...0.55.0) (2026-10-19)


### Features

* **i18n:** add Czech and Ukrainian ([#2010](https://github.com/engram-app/Engram/issues/2010)) ([c3888cc](https://github.com/engram-app/Engram/commit/c3888cc924bc7b0ce02558c7d0177b58acbea079))


### Bug Fixes

* **ci:** pipefail grep flakes + stranded image builds ([#2024](https://github.com/engram-app/Engram/issues/2024)) ([09bbf51](https://github.com/engram-app/Engram/commit/09bbf510cf995cc2e1007828b97f5b8691c29fc9))
* **ci:** retry restore, local deps tag, frontend fingerprint ([#2019](https://github.com/engram-app/Engram/issues/2019)) ([fc49fc2](https://github.com/engram-app/Engram/commit/fc49fc23be1fa87e90cd112ee28f17c52d3b436d))
* **links:** resolve shared basenames in linear time ([#2011](https://github.com/engram-app/Engram/issues/2011)) ([b003ff4](https://github.com/engram-app/Engram/commit/b003ff4d762ba25ca1c7ae53ca71cae0164d2ae0))
* **mcp:** stop append_to_note overwrites, echo stored paths; uk Monthly ([#2033](https://github.com/engram-app/Engram/issues/2033)) ([0ce524b](https://github.com/engram-app/Engram/commit/0ce524ba735fac998c1524851385fc498981793e))
* **test:** grep here-strings, not pipes, under pipefail ([#2023](https://github.com/engram-app/Engram/issues/2023)) ([0356b5d](https://github.com/engram-app/Engram/commit/0356b5dd76b7906255c018b9547ec5a7c9e2e4f8))
* **test:** preload all modules before the suite ([#2021](https://github.com/engram-app/Engram/issues/2021)) ([1544c08](https://github.com/engram-app/Engram/commit/1544c086d6835cc62ac1d91c50c629174bfb17e6))


### Performance Improvements

* **ci:** cancel superseded runs, partition unit tests ([#2015](https://github.com/engram-app/Engram/issues/2015)) ([bd59732](https://github.com/engram-app/Engram/commit/bd59732c4a5f2519125892933aa8d9f99e2f948c))
* **ci:** stop PR ci waiting on report-only e2e ([#2013](https://github.com/engram-app/Engram/issues/2013)) ([d89ace8](https://github.com/engram-app/Engram/commit/d89ace80ebe682a0dcc7b7511d980fdf8c108e28))
* cut web CPU during first syncs ([#2020](https://github.com/engram-app/Engram/issues/2020)) ([f5bb607](https://github.com/engram-app/Engram/commit/f5bb6075a2e01a2b56922eb661e16ed7208c6026))
* **docker:** prebuilt deps image, compile app only ([#2014](https://github.com/engram-app/Engram/issues/2014)) ([7127315](https://github.com/engram-app/Engram/commit/712731560c987e6e0e97f416f19b6b6c938595b6))

## [0.54.0](https://github.com/engram-app/Engram/compare/0.53.1...0.54.0) (2026-10-18)


### Features

* **billing:** Free tier is 3,000 notes, all searchable ([#2004](https://github.com/engram-app/Engram/issues/2004)) ([c505df5](https://github.com/engram-app/Engram/commit/c505df5d672c8e15b6eb861eb2f9bfd8f420709b))
* **i18n:** add Turkish, Polish and Indonesian ([#2000](https://github.com/engram-app/Engram/issues/2000)) ([fe8b826](https://github.com/engram-app/Engram/commit/fe8b826d3c08dacd6e75a0a6ee8201ea6dc7ccaf))
* **oauth:** open the vault on Approve; onboarding v2 review fixes ([#2003](https://github.com/engram-app/Engram/issues/2003)) ([be146cc](https://github.com/engram-app/Engram/commit/be146cc59c62855fca4335aba9ecb2c7e87c57d8))
* **oauth:** per-vault access levels, mcp:read, editable connections ([#1996](https://github.com/engram-app/Engram/issues/1996)) ([90b9d68](https://github.com/engram-app/Engram/commit/90b9d68dee6ddd385ade280a2cee39a644929284))
* **onboarding:** onboarding v2, terms-only wizard and in-app survey ([#1993](https://github.com/engram-app/Engram/issues/1993)) ([7b7cbe5](https://github.com/engram-app/Engram/commit/7b7cbe55fd89a981fe12cfd184867933ed63828f))


### Bug Fixes

* CIMD JWKS exec time + socket token retry ([#2006](https://github.com/engram-app/Engram/issues/2006)) ([3f038f6](https://github.com/engram-app/Engram/commit/3f038f619a23c0f91451eca37abe90327ebcc926))
* **oauth:** harden per-vault access ([#1996](https://github.com/engram-app/Engram/issues/1996) review fixes) ([#2007](https://github.com/engram-app/Engram/issues/2007)) ([1250471](https://github.com/engram-app/Engram/commit/125047150fdd00f548591898eaa26741c0a4acee))


### Performance Improvements

* prod hot paths, metrics export, path sanitize ([#2005](https://github.com/engram-app/Engram/issues/2005)) ([ecfb287](https://github.com/engram-app/Engram/commit/ecfb287498088a1b2609e1edcea90be64cfb9994))

## [0.53.1](https://github.com/engram-app/Engram/compare/0.53.0...0.53.1) (2026-10-16)


### Bug Fixes

* **oauth:** turn on audience-bound tokens and RFC 9207 iss ([#1997](https://github.com/engram-app/Engram/issues/1997)) ([25570d1](https://github.com/engram-app/Engram/commit/25570d19bba3fa930a27844d4490415da42d557d)), closes [#1974](https://github.com/engram-app/Engram/issues/1974)
* **onboarding:** connector signups return to consent; one-row notice ([#1991](https://github.com/engram-app/Engram/issues/1991)) ([998c051](https://github.com/engram-app/Engram/commit/998c051549c5c6057939a79715f35a9f8daf1a16))

## [0.53.0](https://github.com/engram-app/Engram/compare/0.52.0...0.53.0) (2026-10-16)


### Features

* **account:** self-serve analytics opt-out in Settings ([#1989](https://github.com/engram-app/Engram/issues/1989)) ([6e881ea](https://github.com/engram-app/Engram/commit/6e881ea98113544f5885385f6bb0c8d41c30f94a))


### Bug Fixes

* drop stale Free-tier connection copy ([#1988](https://github.com/engram-app/Engram/issues/1988)) ([9cc07a2](https://github.com/engram-app/Engram/commit/9cc07a23919ae061c5c2b5316bc2df5cae72acea))
* **i18n:** record locale before the app shell ([#1992](https://github.com/engram-app/Engram/issues/1992)) ([ad2514a](https://github.com/engram-app/Engram/commit/ad2514a0c08977f558d25c630e6af16a2d92023d))
* **oauth:** spec conformance hardening + real-vendor flow tests ([#1994](https://github.com/engram-app/Engram/issues/1994)) ([05afbd4](https://github.com/engram-app/Engram/commit/05afbd411216b1c3be82c3d5f7205cc6a8e857bd)), closes [#1977](https://github.com/engram-app/Engram/issues/1977)

## [0.52.0](https://github.com/engram-app/Engram/compare/0.51.1...0.52.0) (2026-10-15)


### Features

* **connections:** verified-only brand marks, Meta Muse, safe Revoke dialog ([#1985](https://github.com/engram-app/Engram/issues/1985)) ([606fc73](https://github.com/engram-app/Engram/commit/606fc7310342469c4ea61a70985db021850a4df4))


### Bug Fixes

* **e2e:** raise pytest and requests floors ([#1976](https://github.com/engram-app/Engram/issues/1976)) ([ebab52e](https://github.com/engram-app/Engram/commit/ebab52e2b2fa117ebc7dc16381403870d64092a9))
* harden MCP OAuth and open API keys to all tiers ([#1981](https://github.com/engram-app/Engram/issues/1981)) ([40c9b28](https://github.com/engram-app/Engram/commit/40c9b28e5ae70eb60cce336654e4c7987e36a2d9))
* sync privacy policy 2026-10-14 (silent) ([#1984](https://github.com/engram-app/Engram/issues/1984)) ([e397f07](https://github.com/engram-app/Engram/commit/e397f07b88e0989d89ba8af8f35bcc2cf8c107f8))

## [0.51.1](https://github.com/engram-app/Engram/compare/0.51.0...0.51.1) (2026-10-14)


### Bug Fixes

* **web:** hold the editor until the note doc syncs ([#1978](https://github.com/engram-app/Engram/issues/1978)) ([b3bb9ff](https://github.com/engram-app/Engram/commit/b3bb9ff46d7a73c4a7cd9ef6f9edad3bb0314b8d))

## [0.51.0](https://github.com/engram-app/Engram/compare/0.50.2...0.51.0) (2026-10-14)


### Features

* **accounts:** record each user's UI language ([#1944](https://github.com/engram-app/Engram/issues/1944)) ([6a78bd9](https://github.com/engram-app/Engram/commit/6a78bd9b659eca11308e152baf6fe7e13dfa9c70))
* **analytics:** identified PostHog persons behind Engram.Analytics ([#1959](https://github.com/engram-app/Engram/issues/1959)) ([7c8b58d](https://github.com/engram-app/Engram/commit/7c8b58d421cc518691a5a843c390b348bf639c2d))
* **legal:** automatic legal change notices in every language ([#1967](https://github.com/engram-app/Engram/issues/1967)) ([14d040a](https://github.com/engram-app/Engram/commit/14d040a8074fe100e09b4be6d61232a2c94e4aaa))
* **web:** Obsidian-style mobile pass, Lighthouse CI, faster load ([#1968](https://github.com/engram-app/Engram/issues/1968)) ([7dc2aa2](https://github.com/engram-app/Engram/commit/7dc2aa248f3283927b9160f0a44218828143012b))


### Bug Fixes

* **email:** grammatical legal notices in every language ([#1971](https://github.com/engram-app/Engram/issues/1971)) ([5082548](https://github.com/engram-app/Engram/commit/50825482b2f00c0e3885c4eaa39433a3cd8c0f24))
* **frontend:** report broken API requests to Loki ([#1958](https://github.com/engram-app/Engram/issues/1958)) ([2386d4d](https://github.com/engram-app/Engram/commit/2386d4d902b66c5f03d3d67a1e4ba95620562611))
* **i18n:** sort source files before key scan ([#1963](https://github.com/engram-app/Engram/issues/1963)) ([cd80d28](https://github.com/engram-app/Engram/commit/cd80d28b80be204172eb5aadc4b8af50e4f4d7eb))

## [0.50.2](https://github.com/engram-app/Engram/compare/0.50.1...0.50.2) (2026-10-13)


### Bug Fixes

* **ci:** reap runner disk daily on every host ([#1953](https://github.com/engram-app/Engram/issues/1953)) ([5cc8d78](https://github.com/engram-app/Engram/commit/5cc8d78f2983b1d9417b8f0ac5afbb5906d3e5cd))
* **cors:** allow X-Idempotency-Key in preflight ([#1955](https://github.com/engram-app/Engram/issues/1955)) ([3ef34fe](https://github.com/engram-app/Engram/commit/3ef34fec5046b7e0e0e77b77e55a004e7e9c46b0))

## [0.50.1](https://github.com/engram-app/Engram/compare/0.50.0...0.50.1) (2026-10-13)


### Bug Fixes

* **ci:** keep CI stacks out of the install census ([#1950](https://github.com/engram-app/Engram/issues/1950)) ([f6a42aa](https://github.com/engram-app/Engram/commit/f6a42aa791e64fe983efe19b25f8d6db4d338899))
* **i18n:** reject English echoes, add pins and translator descriptions ([#1952](https://github.com/engram-app/Engram/issues/1952)) ([4d44ce0](https://github.com/engram-app/Engram/commit/4d44ce090785b7d7efeb4353edfdcd93a24726c7))

## [0.50.0](https://github.com/engram-app/Engram/compare/0.49.0...0.50.0) (2026-10-12)


### Features

* ask why on account deletion, cancel + delete as dialogs ([#1940](https://github.com/engram-app/Engram/issues/1940)) ([b0954ed](https://github.com/engram-app/Engram/commit/b0954edcd130398abb2d32c20e3f781c7e543a17))
* feedback categories, mood, reply consent, MCP send_feedback ([#1946](https://github.com/engram-app/Engram/issues/1946)) ([92ef0a2](https://github.com/engram-app/Engram/commit/92ef0a20a48528b0ba1e3fee4df7e6d4e338581c))
* **i18n:** translategemma pipeline, typed UI text, vi and ms ([#1945](https://github.com/engram-app/Engram/issues/1945)) ([e8bff81](https://github.com/engram-app/Engram/commit/e8bff8131a7e8744321d0982b278592afca16afb))
* **mcp:** add delete_attachment tool ([#1942](https://github.com/engram-app/Engram/issues/1942)) ([ff06c77](https://github.com/engram-app/Engram/commit/ff06c7758026a914820e9b634543d938222eadb2))

## [0.49.0](https://github.com/engram-app/Engram/compare/0.48.0...0.49.0) (2026-10-11)


### Features

* **metrics:** count KMS requests for free-tier alert ([#1938](https://github.com/engram-app/Engram/issues/1938)) ([32ebdac](https://github.com/engram-app/Engram/commit/32ebdac5a150eeddcc0073402ec8056c4881eb3e))

## [0.48.0](https://github.com/engram-app/Engram/compare/0.47.1...0.48.0) (2026-10-11)


### Features

* user-voice survey step, cancel reason and feedback box ([#1935](https://github.com/engram-app/Engram/issues/1935)) ([6f348e7](https://github.com/engram-app/Engram/commit/6f348e7730bd4965e23be7734613b534edd8b93c))

## [0.47.1](https://github.com/engram-app/Engram/compare/0.47.0...0.47.1) (2026-10-10)


### Performance Improvements

* central read-through cache and per-request query budgets ([#1927](https://github.com/engram-app/Engram/issues/1927)) ([44e8b20](https://github.com/engram-app/Engram/commit/44e8b200345ffa922b73c120536d54ef72d728c1))

## [0.47.0](https://github.com/engram-app/Engram/compare/0.46.0...0.47.0) (2026-10-10)


### Features

* **mcp:** serve notes as resources with path completion ([#1924](https://github.com/engram-app/Engram/issues/1924)) ([e6f19ed](https://github.com/engram-app/Engram/commit/e6f19ed85a18292fc50faf572f7c5fdbde1ee6f0))


### Bug Fixes

* fail queued crdt ops on permanent join refusal ([#1922](https://github.com/engram-app/Engram/issues/1922)) ([3609379](https://github.com/engram-app/Engram/commit/3609379a1b2484d62329647b149a15230c77fdd4))
* read request bodies in 64 KB socket reads ([#1926](https://github.com/engram-app/Engram/issues/1926)) ([08c1cd4](https://github.com/engram-app/Engram/commit/08c1cd431e81e48c03e1757e2bd5bf2f07aad59a))

## [0.46.0](https://github.com/engram-app/Engram/compare/0.45.0...0.46.0) (2026-10-09)


### Features

* **mcp:** serve prompts as slash commands, auto-publish to LobeHub ([#1921](https://github.com/engram-app/Engram/issues/1921)) ([d4bd3e5](https://github.com/engram-app/Engram/commit/d4bd3e506e0d0de0759843627f62eef3a88083ad))


### Bug Fixes

* **ci:** cache squawk and retry release downloads ([#1920](https://github.com/engram-app/Engram/issues/1920)) ([b9e1c3e](https://github.com/engram-app/Engram/commit/b9e1c3ed2b5f7124297e6e74c30a37e7377e860c))
* **mcp:** match server card name to the registry entry ([#1917](https://github.com/engram-app/Engram/issues/1917)) ([588eced](https://github.com/engram-app/Engram/commit/588eced87f03d1c126735cfe7fa8b74ce3c74e1d))

## [0.45.0](https://github.com/engram-app/Engram/compare/0.44.0...0.45.0) (2026-10-09)


### Features

* **crypto:** compress-then-encrypt on, plus self-healing re-encode ([#1911](https://github.com/engram-app/Engram/issues/1911)) ([510049b](https://github.com/engram-app/Engram/commit/510049b80789f2bace4cd8d76dd6c9d653ef6817))
* **mcp:** conform server card to the v1 spec ([#1916](https://github.com/engram-app/Engram/issues/1916)) ([b2fbbed](https://github.com/engram-app/Engram/commit/b2fbbedb725a1c4d1788adff9372008b5f5c37b8))
* **obs:** export WebSocket connections and frame rate ([#1914](https://github.com/engram-app/Engram/issues/1914)) ([619fb76](https://github.com/engram-app/Engram/commit/619fb76e22c1805b92b0440d83c5533598cd2fb2))


### Bug Fixes

* **notes:** repath Qdrant points on crdt_create renames ([#1912](https://github.com/engram-app/Engram/issues/1912)) ([7547a3c](https://github.com/engram-app/Engram/commit/7547a3cd2a20cdb448e705a07069b0e1e9ba377d))

## [0.44.0](https://github.com/engram-app/Engram/compare/0.43.0...0.44.0) (2026-10-08)


### Features

* **crypto:** one Rust envelope engine in engram_core (reads compressed format) ([#1904](https://github.com/engram-app/Engram/issues/1904)) ([5d12fe9](https://github.com/engram-app/Engram/commit/5d12fe9e9223dce040a2316130ab3b3d9f6961bc))
* **frontend:** translate the web app into ten languages ([#1896](https://github.com/engram-app/Engram/issues/1896)) ([7709b19](https://github.com/engram-app/Engram/commit/7709b1909edd6609056566cfc2b64e78e1a6696b))
* **link:** name a connection and rework the vault picker ([#1893](https://github.com/engram-app/Engram/issues/1893)) ([ae961e7](https://github.com/engram-app/Engram/commit/ae961e735e08831ffe6be8a5e0d8e497a87c6f0a))
* **link:** warn Free users at the vault cap ([#1901](https://github.com/engram-app/Engram/issues/1901)) ([ada259e](https://github.com/engram-app/Engram/commit/ada259e90e8049b8b489e129f3d8d3de334606c4))
* **mcp:** server card + configurable gateway origins (unblocks Smithery) ([#1905](https://github.com/engram-app/Engram/issues/1905)) ([bc69197](https://github.com/engram-app/Engram/commit/bc691970269e1c90b99166c36cc8f6bf53c2cf17))


### Bug Fixes

* **ci:** create the GitHub Release with the App token ([#1894](https://github.com/engram-app/Engram/issues/1894)) ([b4258df](https://github.com/engram-app/Engram/commit/b4258df44349d3ecbeeaddc291828391f457b85a))
* **frontend:** Obsidian-style table editing, comments, and currency-safe math ([#1899](https://github.com/engram-app/Engram/issues/1899)) ([3454c59](https://github.com/engram-app/Engram/commit/3454c59e423d839d83da1fa1ff93b44dd1478fe3))
* **rls:** scope api_keys_discovery to the key-lookup role ([#1903](https://github.com/engram-app/Engram/issues/1903)) ([da6bcf9](https://github.com/engram-app/Engram/commit/da6bcf9ef076c7542aaf3abbd74e5e6e91c1dbc1))


### Performance Improvements

* bound what one document can cost (outline segmenting + per-document caps) ([#1897](https://github.com/engram-app/Engram/issues/1897)) ([8b51967](https://github.com/engram-app/Engram/commit/8b51967070a2f853c8b3fcd7c2502f86f666c579))
* sync + first-sync hot-path audit ([#1877](https://github.com/engram-app/Engram/issues/1877)) ([#1882](https://github.com/engram-app/Engram/issues/1882)) ([96e9664](https://github.com/engram-app/Engram/commit/96e966402c3e498cd3165837db478f0e842d64e1))

## [0.43.0](https://github.com/engram-app/Engram/compare/0.42.0...0.43.0) (2026-10-07)


### Features

* **data-migrations:** completion ledger; self-healing backfills, pruned dead ones ([#1888](https://github.com/engram-app/Engram/issues/1888)) ([26f8f9e](https://github.com/engram-app/Engram/commit/26f8f9e1605689c8e53c36db88a1db46b6dfd45d))
* **history:** note revisions store (outbox + finalize), off in prod ([#1876](https://github.com/engram-app/Engram/issues/1876)) ([3c27a2a](https://github.com/engram-app/Engram/commit/3c27a2a47eb9ef6ad445a13b83bea2f451d6d867))
* **reconcile:** start re-indexing when it becomes due (cap changes, orphan repair, plan changes, deploys) ([dc02bde](https://github.com/engram-app/Engram/commit/dc02bdec4753600dc1f8fb9cc3834c41f5ea4900))


### Bug Fixes

* **billing:** RLS on subscriptions with webhook discovery policy ([#1834](https://github.com/engram-app/Engram/issues/1834)) ([9227a32](https://github.com/engram-app/Engram/commit/9227a324c96d6b5ff3735885e2947ed7a0302b1a))
* **cron:** stagger every cron and run cleanup backstops hourly; expired overrides stop granting within an hour ([dc02bde](https://github.com/engram-app/Engram/commit/dc02bdec4753600dc1f8fb9cc3834c41f5ea4900))
* **security:** admin plane, delegated creds, schema_migrations, key lookup ([#1879](https://github.com/engram-app/Engram/issues/1879)) ([8ea6f75](https://github.com/engram-app/Engram/commit/8ea6f75b80dd2f066318416dbd80ed5e03e2b92b))
* **telemetry:** installs gauge survives a failed poll at boot ([#1857](https://github.com/engram-app/Engram/issues/1857)) ([00fb30e](https://github.com/engram-app/Engram/commit/00fb30e6c7a60d4dc1952170d45f934fa86534e5))


### Performance Improvements

* **crdt:** diff_into_text via a Rust NIF ([#1883](https://github.com/engram-app/Engram/issues/1883)) ([0c9bb04](https://github.com/engram-app/Engram/commit/0c9bb04c96c1c3d001cf8b84ccb8137fd253971c))
* **reconcile:** queue every stale note per sweep, every 5 min, one cross-tenant pass ([dc02bde](https://github.com/engram-app/Engram/commit/dc02bdec4753600dc1f8fb9cc3834c41f5ea4900))

## [0.42.0](https://github.com/engram-app/Engram/compare/0.41.1...0.42.0) (2026-10-05)


### Features

* **chunker:** v3 boundaries with content-anchored splits and folder-free dense embeds ([4fc771c](https://github.com/engram-app/Engram/commit/4fc771cd58e5f12b60f1236d9aff7ce054a4622c))
* **search:** heal stale keyword vectors without an operator ([98126e7](https://github.com/engram-app/Engram/commit/98126e710c312b180f37e73a75eb0af106b7a332))
* **search:** rebuild chunker- and model-stale notes automatically ([98126e7](https://github.com/engram-app/Engram/commit/98126e710c312b180f37e73a75eb0af106b7a332))


### Bug Fixes

* **deps:** bump mint to 1.11.0 for four advisories ([#1861](https://github.com/engram-app/Engram/issues/1861)) ([7a7678d](https://github.com/engram-app/Engram/commit/7a7678d71c464ad6b4ff6e8427d428dad5592d90))
* **native:** segmented parse re-cuts before an open fence instead of doubling ([4fc771c](https://github.com/engram-app/Engram/commit/4fc771cd58e5f12b60f1236d9aff7ce054a4622c))


### Performance Improvements

* **chunker:** port the chunker and frontmatter split to Rust ([4fc771c](https://github.com/engram-app/Engram/commit/4fc771cd58e5f12b60f1236d9aff7ce054a4622c))

## [0.41.1](https://github.com/engram-app/Engram/compare/0.41.0...0.41.1) (2026-10-04)


### Bug Fixes

* **search:** evict avgdl before a sparse reindex ([7e5beba](https://github.com/engram-app/Engram/commit/7e5beba649e097e11eebaed817b6ad355c97a1c3))
* **search:** index title, headings and folder for keywords ([7e5beba](https://github.com/engram-app/Engram/commit/7e5beba649e097e11eebaed817b6ad355c97a1c3))


### Performance Improvements

* **indexing:** batch chunk fingerprints in one NIF call ([7e5beba](https://github.com/engram-app/Engram/commit/7e5beba649e097e11eebaed817b6ad355c97a1c3))
* **indexing:** pack and JSON-encode vectors in Rust ([7e5beba](https://github.com/engram-app/Engram/commit/7e5beba649e097e11eebaed817b6ad355c97a1c3))
* **search:** decode Qdrant query responses in Rust ([7e5beba](https://github.com/engram-app/Engram/commit/7e5beba649e097e11eebaed817b6ad355c97a1c3))
* **search:** run the MMR rerank in a Rust NIF ([7e5beba](https://github.com/engram-app/Engram/commit/7e5beba649e097e11eebaed817b6ad355c97a1c3))

## [0.41.0](https://github.com/engram-app/Engram/compare/0.40.0...0.41.0) (2026-10-04)


### Features

* **frontend:** editor, upload and navigation polish ([#1848](https://github.com/engram-app/Engram/issues/1848)) ([802815f](https://github.com/engram-app/Engram/commit/802815fb91fe52b4595a6af2fb9b3ebf66606a00))
* **keyword:** encode keyword vectors in a Rust NIF (15-43x faster) with native memory metrics ([edba447](https://github.com/engram-app/Engram/commit/edba447138f27b98156e3c1644f0e7d74d28f8ef))
* **keyword:** sparse-only keyword re-index with no embedding spend ([edba447](https://github.com/engram-app/Engram/commit/edba447138f27b98156e3c1644f0e7d74d28f8ef))
* **telemetry:** self-host install census (on by default, ENGRAM_TELEMETRY=false to disable) ([#1828](https://github.com/engram-app/Engram/issues/1828)) ([ea66e30](https://github.com/engram-app/Engram/commit/ea66e304add317d477e0d98a448aed0456c0005f))


### Bug Fixes

* **attachments:** detect MIME types with the mime library ([2a2304c](https://github.com/engram-app/Engram/commit/2a2304cff81a54a1b3f0a3374629683ebfc10285))
* export 24h cap, cron alert secret, editor search panel ([#1842](https://github.com/engram-app/Engram/issues/1842)) ([774408a](https://github.com/engram-app/Engram/commit/774408a672e0948cc457919e010e41353b898978))
* **search:** re-index resurrected notes ([#1847](https://github.com/engram-app/Engram/issues/1847)) ([6c86e8b](https://github.com/engram-app/Engram/commit/6c86e8b601bcff101dfd328bb5e6c6804c11a934)), closes [#1610](https://github.com/engram-app/Engram/issues/1610)
* **search:** show a note's current title after a rename ([edba447](https://github.com/engram-app/Engram/commit/edba447138f27b98156e3c1644f0e7d74d28f8ef))
* **security:** revoke engram_app writes on plans, canaries ([#1850](https://github.com/engram-app/Engram/issues/1850)) ([20323d1](https://github.com/engram-app/Engram/commit/20323d1a7ce6efbe5886ee8124738dbcf5c8cf95))
* **telemetry:** grant engram_app on the census tables explicitly ([#1839](https://github.com/engram-app/Engram/issues/1839)) ([577ae64](https://github.com/engram-app/Engram/commit/577ae647d05357d64845593376776e2511a17f3d))
* **telemetry:** remove the first-run notice card from the home screen ([#1843](https://github.com/engram-app/Engram/issues/1843)) ([caec096](https://github.com/engram-app/Engram/commit/caec09665c3d0ded17ad8b1b164a1f22f32913cd))
* **viewer:** render embeds from the parsed tree ([2a2304c](https://github.com/engram-app/Engram/commit/2a2304cff81a54a1b3f0a3374629683ebfc10285))
* **viewer:** stop gray-matter from eval'ing note frontmatter ([2a2304c](https://github.com/engram-app/Engram/commit/2a2304cff81a54a1b3f0a3374629683ebfc10285))


### Performance Improvements

* **indexing:** pack sparse and dense vectors, parse links once per edit ([edba447](https://github.com/engram-app/Engram/commit/edba447138f27b98156e3c1644f0e7d74d28f8ef))
* **links:** extract links in a Rust NIF ([2a2304c](https://github.com/engram-app/Engram/commit/2a2304cff81a54a1b3f0a3374629683ebfc10285))
* **notes:** extract title and tags in a Rust NIF ([2a2304c](https://github.com/engram-app/Engram/commit/2a2304cff81a54a1b3f0a3374629683ebfc10285))

## [0.40.0](https://github.com/engram-app/Engram/compare/0.39.0...0.40.0) (2026-10-04)


### Features

* **web:** multi-select notes in the file tree ([#1829](https://github.com/engram-app/Engram/issues/1829)) ([39d329b](https://github.com/engram-app/Engram/commit/39d329bb538a5a2ee2c07036c25f2091fb37da45))


### Bug Fixes

* Clerk 404 on delete, chunk heading schema, LRU test flake, MMR dot ([#1823](https://github.com/engram-app/Engram/issues/1823)) ([a87c4c6](https://github.com/engram-app/Engram/commit/a87c4c67cd7cd2f6a9e6e12e9663a8bf66b2f48e))
* **mcp:** log stream-probe 405 at info, not warning ([#1832](https://github.com/engram-app/Engram/issues/1832)) ([6700919](https://github.com/engram-app/Engram/commit/67009194af6b782d716e7d8c85f5f6773de73d01))
* **mcp:** no other assistants in the ChatGPT listing; add demo video ([#1825](https://github.com/engram-app/Engram/issues/1825)) ([84aa6da](https://github.com/engram-app/Engram/commit/84aa6da5194c73f9e713ea45578762219cf733ca))
* stop worker OOM crash-loop on notes with inline base64 images ([#1835](https://github.com/engram-app/Engram/issues/1835)) ([fab4a7d](https://github.com/engram-app/Engram/commit/fab4a7d45a1c929fdff848228151a154bc06c3e5))

## [0.39.0](https://github.com/engram-app/Engram/compare/0.38.1...0.39.0) (2026-10-01)


### Features

* **analytics:** track Obsidian sync and MCP activity in PostHog ([#1813](https://github.com/engram-app/Engram/issues/1813)) ([5bddc91](https://github.com/engram-app/Engram/commit/5bddc918b78a06f3bb5e49b58e78e59b5a570184))
* **analytics:** track onboarding clicks we could not see ([#1821](https://github.com/engram-app/Engram/issues/1821)) ([7bd33f8](https://github.com/engram-app/Engram/commit/7bd33f823b2c46b919fbdf8891e301ff3afa2452))


### Bug Fixes

* **onboarding:** let Free users reach the plan picker from Upgrade ([#1814](https://github.com/engram-app/Engram/issues/1814)) ([8a189a1](https://github.com/engram-app/Engram/commit/8a189a12236aadc508245b2ea81958d8a60bf9e4))

## [0.38.1](https://github.com/engram-app/Engram/compare/0.38.0...0.38.1) (2026-09-30)


### Bug Fixes

* **vaults:** stop storing plaintext vault slugs ([#1818](https://github.com/engram-app/Engram/issues/1818)) ([c94de48](https://github.com/engram-app/Engram/commit/c94de4803e0b84078df661c4694df54a7252e56e))

## [0.38.0](https://github.com/engram-app/Engram/compare/0.37.0...0.38.0) (2026-09-30)


### Features

* **mcp:** serve the OpenAI apps domain challenge ([#1811](https://github.com/engram-app/Engram/issues/1811)) ([8d2ef68](https://github.com/engram-app/Engram/commit/8d2ef68f23862de3db021c1da5c38d1933113917))

## [0.37.0](https://github.com/engram-app/Engram/compare/0.36.0...0.37.0) (2026-09-30)


### Features

* **mcp:** parity params for search, read and edit ([#1800](https://github.com/engram-app/Engram/issues/1800)) ([6672ba4](https://github.com/engram-app/Engram/commit/6672ba4ec72bb867ec1df3eab0b292ece0a208e3))


### Bug Fixes

* **sync:** release a filemeta_v0 claim for a note that never arrives ([#1801](https://github.com/engram-app/Engram/issues/1801)) ([0f810bd](https://github.com/engram-app/Engram/commit/0f810bdd7f8d8e78298c4815e99373873c498352))
* **vaults:** derive vault slugs on read; stop leaking them in exports ([#1808](https://github.com/engram-app/Engram/issues/1808)) ([8581869](https://github.com/engram-app/Engram/commit/8581869d60b43a106028e623b4a9538c450d79ad))

## [0.36.0](https://github.com/engram-app/Engram/compare/0.35.0...0.36.0) (2026-09-27)


### Features

* **mcp:** consolidate to 17 tools (edit_note, get_notes, list_folder) ([#1789](https://github.com/engram-app/Engram/issues/1789)) ([e6091f0](https://github.com/engram-app/Engram/commit/e6091f0e73743439b3689b4bf4a7ac6ec591e8a0))
* **vaults:** add slug_hmac and derivable slugs (expand) ([#1797](https://github.com/engram-app/Engram/issues/1797)) ([dbf3116](https://github.com/engram-app/Engram/commit/dbf31164bca634de798f7af8ccc25af0866ec168))


### Bug Fixes

* **privacy:** scrub client telemetry at ingest and in the SPA ([#1795](https://github.com/engram-app/Engram/issues/1795)) ([9f220a7](https://github.com/engram-app/Engram/commit/9f220a7bef32db170dd8d224effe98e655b3c57d))
* **privacy:** stop storing plaintext chunk headings ([#1796](https://github.com/engram-app/Engram/issues/1796)) ([100cebd](https://github.com/engram-app/Engram/commit/100cebd1aa6ba4b12a3f31a4e1b86132e432c910))
* **schema:** redact decrypted fields from inspect ([#1785](https://github.com/engram-app/Engram/issues/1785)) ([d9f4ff1](https://github.com/engram-app/Engram/commit/d9f4ff163004627dce9ecd6fa1ca4bc571eb6586))
* **security:** keep user data out of logs, traces and Sentry ([#1791](https://github.com/engram-app/Engram/issues/1791)) ([d671634](https://github.com/engram-app/Engram/commit/d6716342592ad93ad6e4a0c8faac03fe4cf64ade))

## [0.35.0](https://github.com/engram-app/Engram/compare/0.34.0...0.35.0) (2026-09-26)


### Features

* **mcp:** gate MCP tool definitions on TDQS ([#1781](https://github.com/engram-app/Engram/issues/1781)) ([5fdbcb0](https://github.com/engram-app/Engram/commit/5fdbcb04d3ed1ce0b3d1a7758800a3bc4bb1b518))


### Bug Fixes

* **crdt:** stop one live room from pinning the LRU in paced mode ([#1778](https://github.com/engram-app/Engram/issues/1778)) ([bf5ffe9](https://github.com/engram-app/Engram/commit/bf5ffe98531495982381300335f50228847ef950))
* **e2e:** assert test_77 transport by count, not wall clock ([#1773](https://github.com/engram-app/Engram/issues/1773)) ([27072e3](https://github.com/engram-app/Engram/commit/27072e3954546184952490f996d449517689bdaa))
* **onboarding:** detour plugin-first signups through the wizard ([#1776](https://github.com/engram-app/Engram/issues/1776)) ([e458445](https://github.com/engram-app/Engram/commit/e458445c0dc2d9649ab6f3675ecff86df8ae8d61))
* **rls:** clear app.current_tenant when with_tenant exits ([#1779](https://github.com/engram-app/Engram/issues/1779)) ([0775d24](https://github.com/engram-app/Engram/commit/0775d24874a9529b0d47ec0048217f518bba4850))
* **rls:** dedicated engram_maintenance role for the maintenance pool ([#1774](https://github.com/engram-app/Engram/issues/1774)) ([68ee3db](https://github.com/engram-app/Engram/commit/68ee3db146b16625740872e85458f0c970b4eb05))
* **rls:** put account_exports under the tenant policy ([#1759](https://github.com/engram-app/Engram/issues/1759)) ([0a0b4c9](https://github.com/engram-app/Engram/commit/0a0b4c99948db7bc9768800f563b50a7119125ea))
* **rls:** route subscriptions access for tenant policy ([#1771](https://github.com/engram-app/Engram/issues/1771)) ([21c517f](https://github.com/engram-app/Engram/commit/21c517f1c8f64a7f9790dd3eae3257a9b0fa2d59))
* **security:** revoke vault-restricted API keys with their vault ([#1770](https://github.com/engram-app/Engram/issues/1770)) ([e6b6a9a](https://github.com/engram-app/Engram/commit/e6b6a9a880253e112245d7f85acac94b8d5faceb))
* **sync:** fire vault_populated past the seeded welcome note ([#1783](https://github.com/engram-app/Engram/issues/1783)) ([8b0cf51](https://github.com/engram-app/Engram/commit/8b0cf518c8a693b48eba5897d32ed2c40f9d0a12))

## [0.34.0](https://github.com/engram-app/Engram/compare/0.33.0...0.34.0) (2026-09-25)


### Features

* **mcp:** describe Engram as AI memory in the registry listing ([#1757](https://github.com/engram-app/Engram/issues/1757)) ([699ce4c](https://github.com/engram-app/Engram/commit/699ce4c4bb25103edf2498d96a359909135e37f8))

## [0.33.0](https://github.com/engram-app/Engram/compare/0.32.0...0.33.0) (2026-09-25)


### Features

* **search:** semantic search for every tier, Free included ([#1760](https://github.com/engram-app/Engram/issues/1760)) ([aeace3b](https://github.com/engram-app/Engram/commit/aeace3b701450f473d635c0807bf3f3b26b456a6))


### Bug Fixes

* **crdt:** evict rooms to the cap, largest vault first ([#1752](https://github.com/engram-app/Engram/issues/1752)) ([8850321](https://github.com/engram-app/Engram/commit/8850321907ea750f70a07d491efc2b489025c242))

## [0.32.0](https://github.com/engram-app/Engram/compare/0.31.1...0.32.0) (2026-09-25)


### Features

* **billing:** log completed Paddle transactions ([#1750](https://github.com/engram-app/Engram/issues/1750)) ([67d1660](https://github.com/engram-app/Engram/commit/67d16600e5202a401b49c5d5797c1d4cf290dacc)), closes [#1737](https://github.com/engram-app/Engram/issues/1737)
* **mcp:** add tool annotations; create_note no longer overwrites ([#1749](https://github.com/engram-app/Engram/issues/1749)) ([a7f3304](https://github.com/engram-app/Engram/commit/a7f3304f298722ce3f781b15faab38a9b3159cf7))

## [0.31.1](https://github.com/engram-app/Engram/compare/0.31.0...0.31.1) (2026-09-25)


### Bug Fixes

* **rls:** run OrphanSweep's authority reads on the maintenance pool ([#1747](https://github.com/engram-app/Engram/issues/1747)) ([c60bc8e](https://github.com/engram-app/Engram/commit/c60bc8e5b3c542e0ae09a155511e10253f244fa6))

## [0.31.0](https://github.com/engram-app/Engram/compare/0.30.0...0.31.0) (2026-09-25)


### Features

* **deploy:** set the engram_app password from the boot DDL path ([#1744](https://github.com/engram-app/Engram/issues/1744)) ([67e688e](https://github.com/engram-app/Engram/commit/67e688e966bd35f4ff5d3b8a6578e9b8f20497bf)), closes [#1649](https://github.com/engram-app/Engram/issues/1649) [#1726](https://github.com/engram-app/Engram/issues/1726)


### Bug Fixes

* **lint:** close two holes that let a tenant-table query through ([#1741](https://github.com/engram-app/Engram/issues/1741)) ([d9308f3](https://github.com/engram-app/Engram/commit/d9308f303beba0f069e24b48e6def9638eafc13f))
* **rls:** the tenancy probe never ran in production ([#1745](https://github.com/engram-app/Engram/issues/1745)) ([2b37223](https://github.com/engram-app/Engram/commit/2b372233fa0c51ccb183bd7d78106525a8677596)), closes [#1726](https://github.com/engram-app/Engram/issues/1726)

## [0.30.0](https://github.com/engram-app/Engram/compare/0.29.0...0.30.0) (2026-09-24)


### Features

* **crdt:** measure CRDT doc bloat (checkpoint span + periodic sweep) ([#1720](https://github.com/engram-app/Engram/issues/1720)) ([d68a950](https://github.com/engram-app/Engram/commit/d68a9505681db2b38ebf905703104843fe5f73bc))


### Bug Fixes

* **billing:** report a checkout that stalls mid-payment ([#1738](https://github.com/engram-app/Engram/issues/1738)) ([a0de78e](https://github.com/engram-app/Engram/commit/a0de78e3454373fdd920b13acbb78c16d4c674f9))
* **e2e:** name why Obsidian died instead of leaving Errno 111 ([#1734](https://github.com/engram-app/Engram/issues/1734)) ([3fc3ed5](https://github.com/engram-app/Engram/commit/3fc3ed52e41923419e03f65b2ec564c1b15f2e4c)), closes [#1522](https://github.com/engram-app/Engram/issues/1522) [#1503](https://github.com/engram-app/Engram/issues/1503)
* **rls:** do not let the probe unlock OrphanSweep, and probe every table ([#1739](https://github.com/engram-app/Engram/issues/1739)) ([5baa41a](https://github.com/engram-app/Engram/commit/5baa41a3fe3cc5fae06a22e624ee017dfe450799))
* **rls:** make TenancyGuard ask what the connection can SEE ([#1736](https://github.com/engram-app/Engram/issues/1736)) ([489fa77](https://github.com/engram-app/Engram/commit/489fa774235d3f296530b94b100c30df7a3b1f5c)), closes [#1726](https://github.com/engram-app/Engram/issues/1726) [#1649](https://github.com/engram-app/Engram/issues/1649)

## [0.29.0](https://github.com/engram-app/Engram/compare/0.28.0...0.29.0) (2026-09-23)


### Features

* **analytics:** PostHog funnel instrumentation, GDPR erasure, and a keyed pseudonymous identity ([#1704](https://github.com/engram-app/Engram/issues/1704)) ([fef5dc2](https://github.com/engram-app/Engram/commit/fef5dc2b7ff883aff9d1cae8f5ea9671dfc2af1a))
* **deploy:** separate migrator credentials from the app pool ([#1674](https://github.com/engram-app/Engram/issues/1674)) ([e318244](https://github.com/engram-app/Engram/commit/e3182443038a2f6cf5ed27b1cb133788f667a016))
* **mcp:** add server.json for the official MCP registry ([#1695](https://github.com/engram-app/Engram/issues/1695)) ([451a5f7](https://github.com/engram-app/Engram/commit/451a5f71b6e36179a90e08d33fe7d0c14b04c199))
* **mcp:** cache hints and the Mcp-Method header check ([#1692](https://github.com/engram-app/Engram/issues/1692)) ([cbfa468](https://github.com/engram-app/Engram/commit/cbfa46834a571a3d26f603dcc5605811f6ffb6d5))
* **mcp:** claim 2025-11-25, reject invalid Origin with 403 ([#1701](https://github.com/engram-app/Engram/issues/1701)) ([e8aadd6](https://github.com/engram-app/Engram/commit/e8aadd6e59c171b307fd17c1671c3221b1b1b283))
* **mcp:** negotiate protocol version, structured tool output ([#1672](https://github.com/engram-app/Engram/issues/1672)) ([98e55fa](https://github.com/engram-app/Engram/commit/98e55fabd2b165b42f5e1f633733ff9fbb0cb7b9))
* **mcp:** serve the 2026-07-28 modern era alongside the legacy one ([#1689](https://github.com/engram-app/Engram/issues/1689)) ([5283fa6](https://github.com/engram-app/Engram/commit/5283fa6654bcc8f0d172f7528ce36a31095cb474))
* **mcp:** structured output for all 21 tools ([#1684](https://github.com/engram-app/Engram/issues/1684)) ([517b32c](https://github.com/engram-app/Engram/commit/517b32c89c368a9dda47f9ce5f0b2aa68e6f46b7))
* **mcp:** vault names as refs, spec-correct error class, handshake logging ([#1657](https://github.com/engram-app/Engram/issues/1657)) ([f9cfa1f](https://github.com/engram-app/Engram/commit/f9cfa1f7c19a6c469b1ee8f8c66341aff323fa12))


### Bug Fixes

* **auth:** carry return_to through sign-up, and resolve it safely ([#1682](https://github.com/engram-app/Engram/issues/1682)) ([76a8564](https://github.com/engram-app/Engram/commit/76a8564c7f970147054b868f72ccc4322cfda704))
* **billing:** retry Paddle cancel on hard-delete failure ([#1673](https://github.com/engram-app/Engram/issues/1673)) ([1cc2aa4](https://github.com/engram-app/Engram/commit/1cc2aa4ed578c5414b9807578235563f7def325d))
* **ci:** give setup-bun a private HOME, stop bun ETXTBSY ([#1604](https://github.com/engram-app/Engram/issues/1604)) ([854ab33](https://github.com/engram-app/Engram/commit/854ab3303e2756e57ba098abe3ebaa0cb0eef700))
* **crypto:** scope the AAD rebind to its tenant ([#1694](https://github.com/engram-app/Engram/issues/1694)) ([5784785](https://github.com/engram-app/Engram/commit/57847858831f673f5d5c4f0a68b9e9b0d9c88f34))
* **crypto:** scope the stale-takeover guard ([#1686](https://github.com/engram-app/Engram/issues/1686)) ([2e45c7a](https://github.com/engram-app/Engram/commit/2e45c7af4365a07f1f16910801903af26ba5e874))
* **export:** scope the size estimate and the streamer reads ([#1693](https://github.com/engram-app/Engram/issues/1693)) ([a350b37](https://github.com/engram-app/Engram/commit/a350b372c0a0cced7b4dca759408f0ad9c42ed09))
* **lifecycle:** scope the hard-delete cascade, fix the RLS harness ([#1691](https://github.com/engram-app/Engram/issues/1691)) ([b64f2bb](https://github.com/engram-app/Engram/commit/b64f2bbbef8ea98a4c1181d66817c5fdbc9dd65c))
* **links:** scope the candidate prefetch to its tenant ([#1724](https://github.com/engram-app/Engram/issues/1724)) ([63e74ad](https://github.com/engram-app/Engram/commit/63e74adbaf1ad86fb0de5062f0bc14431c48c625))
* **links:** scope the rename rewriter's two reads ([#1697](https://github.com/engram-app/Engram/issues/1697)) ([c9da583](https://github.com/engram-app/Engram/commit/c9da583ad440b4161393f7315b714410698360de))
* **links:** short-circuit the linkless prefetch, restore the RLS guard test ([#1725](https://github.com/engram-app/Engram/issues/1725)) ([e20f4a6](https://github.com/engram-app/Engram/commit/e20f4a6761f203ebbdacac3da9855f746461a6f4))
* **mcp:** answer ping instead of Method not found ([#1680](https://github.com/engram-app/Engram/issues/1680)) ([0a62085](https://github.com/engram-app/Engram/commit/0a620855dee84953798b8c5e67c943e962c1f4f8))
* **mcp:** keep a corrupt note deletable ([#1687](https://github.com/engram-app/Engram/issues/1687)) ([948b5f2](https://github.com/engram-app/Engram/commit/948b5f2f989b1946e355b90fa69557a68cd9a72e))
* **mcp:** two modern-era protocol violations ([#1696](https://github.com/engram-app/Engram/issues/1696)) ([d4e86a3](https://github.com/engram-app/Engram/commit/d4e86a3e2f9847d05168b5a667e4d39005efdfbc))
* rescue MCP-first signups from a permanent onboarding 403 ([#1670](https://github.com/engram-app/Engram/issues/1670)) ([80ec292](https://github.com/engram-app/Engram/commit/80ec292d4b76b8019487ee9044f0bf4b3d9ce7f4)), closes [#1666](https://github.com/engram-app/Engram/issues/1666)
* **rls:** let API-key auth read its own credential row ([#1719](https://github.com/engram-app/Engram/issues/1719)) ([98a03b6](https://github.com/engram-app/Engram/commit/98a03b61e5c44b11dcc81f2a6b6598cf546e4326))
* **rls:** make the vault purge fail loudly ([#1723](https://github.com/engram-app/Engram/issues/1723)) ([0a4161f](https://github.com/engram-app/Engram/commit/0a4161fe290bb406f105aa207f7e0053568e7ecf))
* **rls:** scope OAuth vault selection and the vault_populated probe ([#1702](https://github.com/engram-app/Engram/issues/1702)) ([b353fe8](https://github.com/engram-app/Engram/commit/b353fe8b38ab8dfd770bf361503d027a570e5f34))
* **rls:** scope the admin vault purge ([#1722](https://github.com/engram-app/Engram/issues/1722)) ([2fd96fc](https://github.com/engram-app/Engram/commit/2fd96fce411c1d44adf3dc07d68091362e334807))
* **rls:** scope the indexing and links write paths to a tenant ([#1667](https://github.com/engram-app/Engram/issues/1667)) ([b854aa7](https://github.com/engram-app/Engram/commit/b854aa789421c134fc5de928ee19a50b8a74b06c))
* **rls:** scope the keyword re-normalizer, carry user_id in its args ([#1700](https://github.com/engram-app/Engram/issues/1700)) ([8e54298](https://github.com/engram-app/Engram/commit/8e54298d22e8bd7da0cbc4d30a639007791c9cb3))
* **rls:** scope three single-site tenant reads ([#1699](https://github.com/engram-app/Engram/issues/1699)) ([4a9af7f](https://github.com/engram-app/Engram/commit/4a9af7fc4049144a0dc482cc481bfcfbd1f859aa))
* scope per-user DEK rotation sweeps to the tenant ([#1654](https://github.com/engram-app/Engram/issues/1654)) ([6dfdbe2](https://github.com/engram-app/Engram/commit/6dfdbe2084b24bd1df84293b76ec6b6510bb7714))
* tenant-scope RLS call sites (onboarding P0) ([#1679](https://github.com/engram-app/Engram/issues/1679)) ([5dcdcdc](https://github.com/engram-app/Engram/commit/5dcdcdc319f9c8faefb60e20b3610421f351b769))
* **vaults:** scope list_for_ids and the content counts ([#1698](https://github.com/engram-app/Engram/issues/1698)) ([76c58df](https://github.com/engram-app/Engram/commit/76c58df3b1300aa5ee1eb5cf3852567523f0f9da))
* **vaults:** scope vault hard-delete to its tenant ([#1688](https://github.com/engram-app/Engram/issues/1688)) ([0da1cdc](https://github.com/engram-app/Engram/commit/0da1cdce29d81ec84d153b4d597d143ffa8f022f))

## [0.28.0](https://github.com/engram-app/Engram/compare/0.27.2...0.28.0) (2026-09-16)


### Features

* **oauth:** daily CIMD document refresh sweep ([#1658](https://github.com/engram-app/Engram/issues/1658)) ([d220055](https://github.com/engram-app/Engram/commit/d220055b5409a966ce9ae137d1734336ba8c55b2)), closes [#1642](https://github.com/engram-app/Engram/issues/1642)


### Bug Fixes

* **oauth:** accept CIMD docs by permitted methods ([#1653](https://github.com/engram-app/Engram/issues/1653)) ([0601b2a](https://github.com/engram-app/Engram/commit/0601b2ad8e9f5f58edbea1a160be639a6c8b5e0e)), closes [#1634](https://github.com/engram-app/Engram/issues/1634)

## [0.27.2](https://github.com/engram-app/Engram/compare/0.27.1...0.27.2) (2026-09-16)


### Bug Fixes

* **billing:** stop paging on canceled subs from deleted accounts ([#1651](https://github.com/engram-app/Engram/issues/1651)) ([6febb1e](https://github.com/engram-app/Engram/commit/6febb1eb99fce0813b2daba443d0cded249d553a))

## [0.27.1](https://github.com/engram-app/Engram/compare/0.27.0...0.27.1) (2026-09-16)


### Bug Fixes

* **oauth:** log every client refusal, then consolidate OAuth + MCP ([#1645](https://github.com/engram-app/Engram/issues/1645)) ([38a9654](https://github.com/engram-app/Engram/commit/38a965424b342d6e4b88319dff1fde13186a4514))

## [0.27.0](https://github.com/engram-app/Engram/compare/0.26.3...0.27.0) (2026-09-15)


### Features

* **oauth:** accept private_key_jwt on CIMD ([#1637](https://github.com/engram-app/Engram/issues/1637)) ([58b157d](https://github.com/engram-app/Engram/commit/58b157d5ba340847fd9eac8162b4778c3947975b)), closes [#1633](https://github.com/engram-app/Engram/issues/1633)


### Bug Fixes

* **oauth:** derive both auth directions from the document's permitted set ([#1640](https://github.com/engram-app/Engram/issues/1640)) ([59dcf51](https://github.com/engram-app/Engram/commit/59dcf511dfa1ca6a0d3375a4d30c025fc3553c44)), closes [#1633](https://github.com/engram-app/Engram/issues/1633)
* **oauth:** honour a CIMD document's permitted auth methods, not just its preferred one ([#1639](https://github.com/engram-app/Engram/issues/1639)) ([20d0f31](https://github.com/engram-app/Engram/commit/20d0f31d9decaae9601a9b628eda683514d92ba7)), closes [#1633](https://github.com/engram-app/Engram/issues/1633)
* **oauth:** stop persisting a jwks_uri the document cannot use ([#1644](https://github.com/engram-app/Engram/issues/1644)) ([98f6cb6](https://github.com/engram-app/Engram/commit/98f6cb661c13665b8609aa6e040b6ff10eac4609)), closes [#1633](https://github.com/engram-app/Engram/issues/1633)

## [0.26.3](https://github.com/engram-app/Engram/compare/0.26.2...0.26.3) (2026-09-15)


### Bug Fixes

* **indexing:** scope note-count reads to a tenant, not skip the guard ([#1632](https://github.com/engram-app/Engram/issues/1632)) ([1f336bf](https://github.com/engram-app/Engram/commit/1f336bfab1bb11417c2ad3cb82ad587c02d17355))
* **search:** make ReindexKeyword actually re-normalize a vault ([#1477](https://github.com/engram-app/Engram/issues/1477)) ([#1631](https://github.com/engram-app/Engram/issues/1631)) ([4601be9](https://github.com/engram-app/Engram/commit/4601be94c66ffcfeb4a0d06d0a033c87c9bc62e3))
* **search:** rebuild notes whose chunks came from an older chunker ([#1620](https://github.com/engram-app/Engram/issues/1620)) ([#1628](https://github.com/engram-app/Engram/issues/1628)) ([d8e0d2c](https://github.com/engram-app/Engram/commit/d8e0d2cf85206202fb1f03c89bfcf50328ba1f7d))

## [0.26.2](https://github.com/engram-app/Engram/compare/0.26.1...0.26.2) (2026-09-13)


### Bug Fixes

* **billing:** meter only the bytes a pass actually embeds ([#1618](https://github.com/engram-app/Engram/issues/1618)) ([0f9d965](https://github.com/engram-app/Engram/commit/0f9d9650dd3672712ee90ed27a5bb90113f05280))
* **search:** clear chunk hmacs when OrphanSweep flags a note for re-index ([#1607](https://github.com/engram-app/Engram/issues/1607)) ([0f9d965](https://github.com/engram-app/Engram/commit/0f9d9650dd3672712ee90ed27a5bb90113f05280))
* **search:** create missing Qdrant payload indexes so folder, tag, type and date filters work ([#1609](https://github.com/engram-app/Engram/issues/1609)) ([0f9d965](https://github.com/engram-app/Engram/commit/0f9d9650dd3672712ee90ed27a5bb90113f05280))
* **search:** keep the whole note body when frontmatter has multibyte characters or CRLF ([#1605](https://github.com/engram-app/Engram/issues/1605)) ([0f9d965](https://github.com/engram-app/Engram/commit/0f9d9650dd3672712ee90ed27a5bb90113f05280))
* **search:** make chunk reuse tier- and model-aware so upgraded users get semantic search ([#1606](https://github.com/engram-app/Engram/issues/1606)) ([0f9d965](https://github.com/engram-app/Engram/commit/0f9d9650dd3672712ee90ed27a5bb90113f05280))
* **search:** send input_type and output_dimension to Voyage ([#1614](https://github.com/engram-app/Engram/issues/1614)) ([0f9d965](https://github.com/engram-app/Engram/commit/0f9d9650dd3672712ee90ed27a5bb90113f05280))
* **search:** stop deleted notes answering searches ([#1608](https://github.com/engram-app/Engram/issues/1608)) ([0f9d965](https://github.com/engram-app/Engram/commit/0f9d9650dd3672712ee90ed27a5bb90113f05280))


### Performance Improvements

* **search:** make MMR re-ranking linear in the result limit ([#1617](https://github.com/engram-app/Engram/issues/1617)) ([0f9d965](https://github.com/engram-app/Engram/commit/0f9d9650dd3672712ee90ed27a5bb90113f05280))

## [0.26.1](https://github.com/engram-app/Engram/compare/0.26.0...0.26.1) (2026-09-11)


### Bug Fixes

* **frontend:** stop the web sidebar flashing empty; one vault-tree cache, patched by sync events ([#1601](https://github.com/engram-app/Engram/issues/1601)) ([76faa30](https://github.com/engram-app/Engram/commit/76faa301cc57188c6ffd336e571d0958e20ef0f0))
* **logs:** persist forced provenance; stop test_66 asserting a flat zero ([#1599](https://github.com/engram-app/Engram/issues/1599)) ([fc76050](https://github.com/engram-app/Engram/commit/fc76050fdce3aa67986b51b31266d926d3f51b9e))
* **search:** bound embed inputs by bytes, not a density guess ([#1600](https://github.com/engram-app/Engram/issues/1600)) ([7a7c304](https://github.com/engram-app/Engram/commit/7a7c304e77d3262bf0e3ccd25d3467393bab7189))

## [0.26.0](https://github.com/engram-app/Engram/compare/0.25.1...0.26.0) (2026-09-10)


### Features

* **api:** minimum plugin version floor ([#1588](https://github.com/engram-app/Engram/issues/1588)) ([71beaff](https://github.com/engram-app/Engram/commit/71beaff5da530e22a0b4266f576c744fabf360cf))


### Bug Fixes

* **auth:** identify Sentry users, stop relabelling Clerk failures ([#1580](https://github.com/engram-app/Engram/issues/1580)) ([d605fe6](https://github.com/engram-app/Engram/commit/d605fe6cdf4a8e7cfc92e16cb38e0c6e98801e7d))
* **ci:** fan obsidian-update out over both runner hosts ([#1586](https://github.com/engram-app/Engram/issues/1586)) ([1ec5712](https://github.com/engram-app/Engram/commit/1ec571281547cf9801dd8796851bff5dd5faa37e))
* **ci:** repair obsidian-update and plan-triage cron jobs ([#1584](https://github.com/engram-app/Engram/issues/1584)) ([0820ffc](https://github.com/engram-app/Engram/commit/0820ffcf0d4cd9aab308c9356e06c6fad3c6206d))
* **crdt-channel:** hash user_id in logs + record token iat/exp on reject ([#1583](https://github.com/engram-app/Engram/issues/1583)) ([b1f2bc9](https://github.com/engram-app/Engram/commit/b1f2bc95f5f3ba145c74fbf9ba4c642248314936))
* **e2e:** pick the Obsidian app window, not CDP target 0 ([#1590](https://github.com/engram-app/Engram/issues/1590)) ([f9f318a](https://github.com/engram-app/Engram/commit/f9f318ae7b8dc02dd1be41eb804a76914f8233c8))
* **search:** cap chunk size so oversized notes stop poisoning embeds ([#1591](https://github.com/engram-app/Engram/issues/1591)) ([fbd48f3](https://github.com/engram-app/Engram/commit/fbd48f32bd16adf1f931f7cf5502800fa30c939b))
* **sync:** drop dead vault_device_cursors table ([#1582](https://github.com/engram-app/Engram/issues/1582)) ([8de1d49](https://github.com/engram-app/Engram/commit/8de1d49ba0bb40684c9b036f73b8388f07cb1247))


### Performance Improvements

* **search:** embed only the chunks that changed ([#1595](https://github.com/engram-app/Engram/issues/1595)) ([851531a](https://github.com/engram-app/Engram/commit/851531aa0fa01e3422724a941a0e52bb3c925ffa)), closes [#1592](https://github.com/engram-app/Engram/issues/1592)

## [0.25.1](https://github.com/engram-app/Engram/compare/0.25.0...0.25.1) (2026-09-06)


### Bug Fixes

* **crdt:** name the resync trigger so a refocus is not read as a disconnect ([#1579](https://github.com/engram-app/Engram/issues/1579)) ([24714a5](https://github.com/engram-app/Engram/commit/24714a5ed6871b131cacca59e8e06c37cb0249d2))
* **sweep:** reconcile Postgres→Qdrant, not just Qdrant→Postgres ([#1577](https://github.com/engram-app/Engram/issues/1577)) ([bb7b9bd](https://github.com/engram-app/Engram/commit/bb7b9bdff3474c91653d108584de90c226741d99))

## [0.25.0](https://github.com/engram-app/Engram/compare/0.24.1...0.25.0) (2026-09-05)


### Features

* **billing:** pricing v3.1 vault + storage allowances ([#1566](https://github.com/engram-app/Engram/issues/1566)) ([fc36c1b](https://github.com/engram-app/Engram/commit/fc36c1b4084827a36558a0c29edae00e4a9097fe))
* **oauth:** multi-vault consent grants ([#1567](https://github.com/engram-app/Engram/issues/1567)) ([0f0680e](https://github.com/engram-app/Engram/commit/0f0680e1a4c58b698e9c1c8434960c9a7bb2333d))


### Bug Fixes

* **e2e:** search modal no longer renders a blank-query hint ([#1573](https://github.com/engram-app/Engram/issues/1573)) ([b33dd50](https://github.com/engram-app/Engram/commit/b33dd50ddcaa2e68db3f599ce296d3f1644ca8d4))

## [0.24.1](https://github.com/engram-app/Engram/compare/0.24.0...0.24.1) (2026-09-03)


### Bug Fixes

* **ci:** stop e2e-crdt lying, and stop main reporting unrun gates as green ([#1559](https://github.com/engram-app/Engram/issues/1559)) ([84d35b8](https://github.com/engram-app/Engram/commit/84d35b8901524a00412d87507f253683c1793b9c))

## [0.24.0](https://github.com/engram-app/Engram/compare/0.23.0...0.24.0) (2026-09-02)


### Features

* **onboarding:** add dismissible Discord invite to setup checklist ([#1558](https://github.com/engram-app/Engram/issues/1558)) ([156eafb](https://github.com/engram-app/Engram/commit/156eafba4109678af426946d4b9f542c14c1a64f))
* **onboarding:** seed "Welcome to Engram" into every new vault ([#1557](https://github.com/engram-app/Engram/issues/1557)) ([28335a3](https://github.com/engram-app/Engram/commit/28335a3e2e39b394ab6928e8227f0568ab4b4475))


### Bug Fixes

* **billing:** pin Paddle checkout theme, fix dark-mode contrast ([#1555](https://github.com/engram-app/Engram/issues/1555)) ([b60328f](https://github.com/engram-app/Engram/commit/b60328f43bc986511d629f42804d060bc5714755))

## [0.23.0](https://github.com/engram-app/Engram/compare/0.22.0...0.23.0) (2026-09-02)


### Features

* **billing:** publish current usage alongside every metered cap ([#1542](https://github.com/engram-app/Engram/issues/1542)) ([013fe0c](https://github.com/engram-app/Engram/commit/013fe0c1e19ca7e2c5a2e672caba6ec934b970c7))
* **crdt:** room-free write for an idle note (crdt_doc_update) ([#1547](https://github.com/engram-app/Engram/issues/1547)) ([199d168](https://github.com/engram-app/Engram/commit/199d1687ebb1d9cb46420227ff2d9e185e2ab786))
* **crdt:** scrape resident room count against its cap ([#1545](https://github.com/engram-app/Engram/issues/1545)) ([b1af291](https://github.com/engram-app/Engram/commit/b1af291ebe8ef91c01a7effec70d16d222ff1d70)), closes [#1493](https://github.com/engram-app/Engram/issues/1493)


### Bug Fixes

* **billing:** enforce the search cap on the MCP transport ([#1527](https://github.com/engram-app/Engram/issues/1527)) ([1c9e383](https://github.com/engram-app/Engram/commit/1c9e38392cd8e900db38509b2d7a3f6d451d4e26))
* **billing:** make every plan limit hold on every transport ([#1544](https://github.com/engram-app/Engram/issues/1544)) ([856a42d](https://github.com/engram-app/Engram/commit/856a42dbf42dd5282a359551308baf5665ba2c59))
* **billing:** stop re-theming a live inline Paddle checkout ([#1554](https://github.com/engram-app/Engram/issues/1554)) ([a2408f5](https://github.com/engram-app/Engram/commit/a2408f5a60e831eebce5270efaec85c8171a2902))
* **crdt:** a late applier reply must not kill the channel ([#1552](https://github.com/engram-app/Engram/issues/1552)) ([3619f1c](https://github.com/engram-app/Engram/commit/3619f1c2c0a76add700f6ed0375093b2b44496d0))
* **e2e:** mapping-poll ordering + Bypass teardown (partial; [#1503](https://github.com/engram-app/Engram/issues/1503) isolation is not stubbable) ([#1530](https://github.com/engram-app/Engram/issues/1530)) ([7565a45](https://github.com/engram-app/Engram/commit/7565a45255d14699563f54b9016ac4aa5749edfa))
* **e2e:** stop suppression stubbing handleStreamEvent ([#1503](https://github.com/engram-app/Engram/issues/1503)) ([#1525](https://github.com/engram-app/Engram/issues/1525)) ([11b3127](https://github.com/engram-app/Engram/commit/11b3127a3dde2c06373ebdead04c4055df23f70c))
* **indexing:** delete Qdrant points by id, and reap stranded ones ([#1534](https://github.com/engram-app/Engram/issues/1534)) ([b7a8b0c](https://github.com/engram-app/Engram/commit/b7a8b0c466c5c970d95d7cb80b1d190293e1e8d1))
* **logs:** emit the Loki routing decision as a string ([#1543](https://github.com/engram-app/Engram/issues/1543)) ([1ca8a7d](https://github.com/engram-app/Engram/commit/1ca8a7db8cf97126b773c9013ec3264837d29eb7))

## [0.22.0](https://github.com/engram-app/Engram/compare/0.21.2...0.22.0) (2026-08-31)


### Features

* **billing:** publish indexed_notes_cap; normalize the -1 sentinel once ([#1506](https://github.com/engram-app/Engram/issues/1506)) ([820c0e6](https://github.com/engram-app/Engram/commit/820c0e64ed79173f9624d96374c7459abc2e5423))
* **pricing:** Free tier is keyword-only over a 2,000-note index cap ([#1486](https://github.com/engram-app/Engram/issues/1486)) ([438d6d7](https://github.com/engram-app/Engram/commit/438d6d7ec2895bb1cc821a94b793b0ff817a08cd))
* **properties:** frontmatter parity — order, help, type-aware keys, and a tags fix ([#1520](https://github.com/engram-app/Engram/issues/1520)) ([cba172f](https://github.com/engram-app/Engram/commit/cba172f13e1aaaa800cc44c62a0fec858cba2135))


### Bug Fixes

* **e2e:** poll for the note_id mapping in _confirm_room_free ([#1524](https://github.com/engram-app/Engram/issues/1524)) ([b314268](https://github.com/engram-app/Engram/commit/b314268af8d0d9a6a19cf7077e67c7b9eb5f50c8)), closes [#1489](https://github.com/engram-app/Engram/issues/1489)
* **indexing:** move the index-cap sweeps off the request path ([#1515](https://github.com/engram-app/Engram/issues/1515)) ([b844fed](https://github.com/engram-app/Engram/commit/b844fedfd7652171d0da074feb19efb24805e535))
* **indexing:** remediate the [#1486](https://github.com/engram-app/Engram/issues/1486) index-cap review findings ([#1512](https://github.com/engram-app/Engram/issues/1512)) ([8a3ed88](https://github.com/engram-app/Engram/commit/8a3ed88191ee444449440a32ccc87be5a7cbcaf9))
* **indexing:** stop counting notes for uncapped users; unfreeze the cap banner ([#1516](https://github.com/engram-app/Engram/issues/1516)) ([fe074a7](https://github.com/engram-app/Engram/commit/fe074a78e1f46b19068c171b17b89052867b29e7))
* **mcp:** validate required tool args before dispatch ([#1500](https://github.com/engram-app/Engram/issues/1500)) ([c5ea795](https://github.com/engram-app/Engram/commit/c5ea795a31ed824b20188fdaeadb8635c81b73ec))
* **release-notes:** scope SCHEMA-IMPACT PRs to the actual release range ([#1518](https://github.com/engram-app/Engram/issues/1518)) ([8ccec65](https://github.com/engram-app/Engram/commit/8ccec655fd72921875e998a6e9d92611af01e3fa))


### Performance Improvements

* collapse per-request with_tenant blocks on sync/manifest + vault/tree ([#1513](https://github.com/engram-app/Engram/issues/1513)) ([8bf16c8](https://github.com/engram-app/Engram/commit/8bf16c8aa7690e9a5224c31c672e667192e5de34))
* **indexing:** cut the per-job query cost, and give every Oban worker a timeout ([#1504](https://github.com/engram-app/Engram/issues/1504)) ([7f8ba1f](https://github.com/engram-app/Engram/commit/7f8ba1fd692debe5195638b6be9d618124d62537))

## [0.21.2](https://github.com/engram-app/Engram/compare/0.21.1...0.21.2) (2026-08-28)


### Bug Fixes

* **promex:** stop web nodes publishing an Oban gauge they cannot observe ([#1498](https://github.com/engram-app/Engram/issues/1498)) ([888998f](https://github.com/engram-app/Engram/commit/888998fcb99d0c0677b4f1daf43a15d906e018cc))

## [0.21.1](https://github.com/engram-app/Engram/compare/0.21.0...0.21.1) (2026-08-28)


### Bug Fixes

* **oban:** scope crdt_checkpoint 6 to the worker, not every node ([#1488](https://github.com/engram-app/Engram/issues/1488)) ([7be40d5](https://github.com/engram-app/Engram/commit/7be40d5fedc208ffa4c26cc0836b6a32ea215ae1))

## [0.21.0](https://github.com/engram-app/Engram/compare/0.20.0...0.21.0) (2026-08-28)


### Features

* **oban:** split worker execution off web nodes; remove crdt_create_batch ([#1485](https://github.com/engram-app/Engram/issues/1485)) ([84883b5](https://github.com/engram-app/Engram/commit/84883b57abe5891b15f78e5d441ef8bd63f5a649))


### Bug Fixes

* **billing:** checkout defaults to annual ([#1483](https://github.com/engram-app/Engram/issues/1483)) ([9f2ed7e](https://github.com/engram-app/Engram/commit/9f2ed7e00fdf00dd8e887915812a7e427d443158))
* **oban:** survive worker replacement; keep overflow capacity after the split ([#1487](https://github.com/engram-app/Engram/issues/1487)) ([48fedb7](https://github.com/engram-app/Engram/commit/48fedb79bef8778cff7bef5bc841a5c23cc743ce))

## [0.20.0](https://github.com/engram-app/Engram/compare/0.19.1...0.20.0) (2026-08-26)


### Features

* **crdt:** room-free full-state read for cold notes ([#1409](https://github.com/engram-app/Engram/issues/1409)) ([#1467](https://github.com/engram-app/Engram/issues/1467)) ([4127401](https://github.com/engram-app/Engram/commit/41274016e57f27bd0252b7909020faf4cda0755c))
* **mcp:** add get_attachment_upload_target tool ([#1468](https://github.com/engram-app/Engram/issues/1468)) ([f915e97](https://github.com/engram-app/Engram/commit/f915e973b850cd424f0bd9ba4b171867d3086a72))


### Bug Fixes

* **embed:** bulk enqueue must skip notes that already have a pending job ([#1476](https://github.com/engram-app/Engram/issues/1476)) ([1116b30](https://github.com/engram-app/Engram/commit/1116b30fdfbb9ecaffd68254a6919d449ed95712))
* **folders:** web delete of a populated folder removes its contents ([#1472](https://github.com/engram-app/Engram/issues/1472)) ([4341fdc](https://github.com/engram-app/Engram/commit/4341fdc3fb529694ab727d370a63153eaf560691))

## [0.19.1](https://github.com/engram-app/Engram/compare/0.19.0...0.19.1) (2026-08-25)


### Bug Fixes

* **billing:** correct the free-tier limits and make API keys Pro-only ([#1465](https://github.com/engram-app/Engram/issues/1465)) ([49afb36](https://github.com/engram-app/Engram/commit/49afb3649201c61b4fd64207c84c7a53ca94926f))
* **crdt:** first-sync double-write — telemetry, e2e lineage fence, note_links cap ([#1455](https://github.com/engram-app/Engram/issues/1455)) ([8029a84](https://github.com/engram-app/Engram/commit/8029a84b8018d12570686153caa21a58eb855559))
* **e2e:** scope the lineage assertion to each test's own notes ([#1459](https://github.com/engram-app/Engram/issues/1459)) ([5e9f061](https://github.com/engram-app/Engram/commit/5e9f06173c209a48b5c1660053c4552ecc9f59f9))

## [0.19.0](https://github.com/engram-app/Engram/compare/0.18.1...0.19.0) (2026-08-23)


### Features

* **attachments:** send content_hash on the note_changed broadcast ([#1452](https://github.com/engram-app/Engram/issues/1452)) ([2aeca9e](https://github.com/engram-app/Engram/commit/2aeca9e2404e50a81b302f0d572ebf6fc4da8800))


### Performance Improvements

* **attachments:** stop paying for bytes the server already has ([#1448](https://github.com/engram-app/Engram/issues/1448)) ([2126032](https://github.com/engram-app/Engram/commit/21260325f0428d3298f9c8267ede7a6e754d826f))

## [0.18.1](https://github.com/engram-app/Engram/compare/0.18.0...0.18.1) (2026-08-21)


### Bug Fixes

* **link:** don't flash the code form on an auto-verified link ([#1444](https://github.com/engram-app/Engram/issues/1444)) ([4259b83](https://github.com/engram-app/Engram/commit/4259b83ef90b7404657eaa45eb2a659f053ddbb1))


### Performance Improvements

* **indexing:** cut bulk-upload CPU in the keyword-index path ([#1447](https://github.com/engram-app/Engram/issues/1447)) ([007c9e7](https://github.com/engram-app/Engram/commit/007c9e7d6e97189f48af963985aa0f87ece2a446))

## [0.18.0](https://github.com/engram-app/Engram/compare/0.17.0...0.18.0) (2026-08-20)


### Features

* **crdt:** seed genesis content detached, no room per imported file ([#1424](https://github.com/engram-app/Engram/issues/1424)) ([58ba009](https://github.com/engram-app/Engram/commit/58ba009fabd5d5d0d0b234a1a554109d4c49b686))
* **crdt:** tag room_start with the call path that allocated the room ([#1432](https://github.com/engram-app/Engram/issues/1432)) ([1a8a3e6](https://github.com/engram-app/Engram/commit/1a8a3e6cb68c901361f7106c818f0f932c4e670d))


### Bug Fixes

* **auth:** gate WebSocket sync joins on onboarding ([#1426](https://github.com/engram-app/Engram/issues/1426)) ([fc5e68a](https://github.com/engram-app/Engram/commit/fc5e68a5387ae6b9aec9541a0c7710d1e0108998))
* **auth:** gate WebSocket sync on account lifecycle too ([#1431](https://github.com/engram-app/Engram/issues/1431)) ([d3ac780](https://github.com/engram-app/Engram/commit/d3ac78060b536c57c8c8c1ed5f05a319a45e64ec))
* **billing:** one source of truth for limits, and no inverted flags ([#1439](https://github.com/engram-app/Engram/issues/1439)) ([596a617](https://github.com/engram-app/Engram/commit/596a6176229d5074e5e641c4e5d1b226c1887ded))
* **crdt:** checkpoints prune only what they folded ([#1428](https://github.com/engram-app/Engram/issues/1428)) ([b90feb7](https://github.com/engram-app/Engram/commit/b90feb77b71395851d3658dd082da97496388595))
* **crdt:** keep the channel alive when its room is gone ([#1417](https://github.com/engram-app/Engram/issues/1417)) ([736f09e](https://github.com/engram-app/Engram/commit/736f09e6684a373ed2d77b9c14f610f76b763eea)), closes [#1410](https://github.com/engram-app/Engram/issues/1410)
* **crdt:** make a permanently unreadable checkpoint state visible ([#1406](https://github.com/engram-app/Engram/issues/1406)) ([a283966](https://github.com/engram-app/Engram/commit/a28396646235337b464674b8911d3c9b91604193))
* **security:** always mark the refresh cookie Secure, pin CORS by path ([#1423](https://github.com/engram-app/Engram/issues/1423)) ([bdce8dd](https://github.com/engram-app/Engram/commit/bdce8ddb152dbec154a1bf0077cef44f7d6e0a2e))


### Performance Improvements

* **crdt:** skip the tick fold when the tail is empty ([#1437](https://github.com/engram-app/Engram/issues/1437)) ([a999423](https://github.com/engram-app/Engram/commit/a9994239932a0891a5846764dd1b0f64886bf769))
* **sync:** fix the CPU + room-residency causes of the bulk-upload incident ([#1413](https://github.com/engram-app/Engram/issues/1413)) ([2d81298](https://github.com/engram-app/Engram/commit/2d81298de2105547bebee0bfa8b69016ad6e9db7))

## [0.17.0](https://github.com/engram-app/Engram/compare/0.16.0...0.17.0) (2026-08-18)


### Features

* **crdt:** add a tail log for the vault index room ([#1392](https://github.com/engram-app/Engram/issues/1392)) ([d9dae45](https://github.com/engram-app/Engram/commit/d9dae455dbe72c159ff7b1166e655a3abe4867ba))
* **crdt:** drain the per-vault index room on idle (closes [#1152](https://github.com/engram-app/Engram/issues/1152)) ([#1394](https://github.com/engram-app/Engram/issues/1394)) ([7422cbb](https://github.com/engram-app/Engram/commit/7422cbbdc554226b97164b887443ea97280f5a4a))
* **crdt:** make the filemeta_v0 map authoritative for note paths (index-crdt 2, step 2) ([#1388](https://github.com/engram-app/Engram/issues/1388)) ([d92b44e](https://github.com/engram-app/Engram/commit/d92b44e1d85b901a4451f31ba1257fa63303b0de))
* **crdt:** persist the per-vault index snapshot (index-crdt 2, step 1) ([#1387](https://github.com/engram-app/Engram/issues/1387)) ([bc7f34c](https://github.com/engram-app/Engram/commit/bc7f34c2d5d6dd578968e02126e34a6cc90ce7e4))


### Bug Fixes

* **ci:** build the image cache on disk, not in a 4GB tmpfs ([#1385](https://github.com/engram-app/Engram/issues/1385)) ([9244d19](https://github.com/engram-app/Engram/commit/9244d19da105bd73c39fbc5ee3dd11fd963ad8dd))
* **crdt:** crdt_create is the web app's rename, so it must claim (+ the e2e that proves the client half) ([#1399](https://github.com/engram-app/Engram/issues/1399)) ([e8f0bad](https://github.com/engram-app/Engram/commit/e8f0badaa44b9c4eee3f9e3f6f0f270885b9f571))
* **privacy:** audit the safe_reason scope, close 6 leaks it never covered ([#1398](https://github.com/engram-app/Engram/issues/1398)) ([eb2d6a2](https://github.com/engram-app/Engram/commit/eb2d6a245e543903a0b100295cc194d7156f7dc9))
* **privacy:** filter exception reasons across content-handling modules ([#1396](https://github.com/engram-app/Engram/issues/1396)) ([58f3203](https://github.com/engram-app/Engram/commit/58f32033a617e6fb7c7816aef1bc21d07a9c1d5a))
* **web:** stop deleted-note red screen and file-tree reconnect flash ([#1404](https://github.com/engram-app/Engram/issues/1404)) ([d267f4e](https://github.com/engram-app/Engram/commit/d267f4e6379c5da2007b68072c01d204686e387f))

## [0.16.0](https://github.com/engram-app/Engram/compare/0.15.1...0.16.0) (2026-08-15)


### Features

* **crdt:** bound room lifetime by draining idle rooms, not killing them ([#1382](https://github.com/engram-app/Engram/issues/1382)) ([21f8902](https://github.com/engram-app/Engram/commit/21f89023a116b6428129bf1f174f709d8e1c635a))
* **crdt:** per-vault index room + channel plumbing (index-crdt 1) ([#1383](https://github.com/engram-app/Engram/issues/1383)) ([171f72c](https://github.com/engram-app/Engram/commit/171f72c3efcc0c64ce94af99133fa831a7e5dba0))
* **link:** auto-verify a code arriving in the URL ([#1381](https://github.com/engram-app/Engram/issues/1381)) ([6098c85](https://github.com/engram-app/Engram/commit/6098c855435db47693e3362cf8020e47d4564940))


### Bug Fixes

* **auth:** quiet the device-flow happy path, attribute its callers ([#1373](https://github.com/engram-app/Engram/issues/1373)) ([14c5629](https://github.com/engram-app/Engram/commit/14c562905ef1cb716e9fd243ee06142aeed18723))
* **folders:** re-assert folder membership at delete time ([#1374](https://github.com/engram-app/Engram/issues/1374)) ([94a4df1](https://github.com/engram-app/Engram/commit/94a4df1fb7b97d1fbf59e3c4480a615cccd4430a))
* search ReadTimeout is a client budget, not a slow fan-out ([#1371](https://github.com/engram-app/Engram/issues/1371)) ([8b8ddad](https://github.com/engram-app/Engram/commit/8b8ddadb4c9cbf0f07a2e8590184fd7c86af0099))
* **sync:** serve the CRDT authority when the content facade lags ([#1375](https://github.com/engram-app/Engram/issues/1375)) ([b2dda6c](https://github.com/engram-app/Engram/commit/b2dda6cf419bc66ba3cda629c1176edf1385f158))

## [0.15.1](https://github.com/engram-app/Engram/compare/0.15.0...0.15.1) (2026-08-12)


### Bug Fixes

* **backfill:** scope operator discovery reads to each tenant ([#1355](https://github.com/engram-app/Engram/issues/1355)) ([ae6b994](https://github.com/engram-app/Engram/commit/ae6b994218eb6959893b8da51c51b9bb45e0eb48)), closes [#1311](https://github.com/engram-app/Engram/issues/1311) [#1349](https://github.com/engram-app/Engram/issues/1349) [#1350](https://github.com/engram-app/Engram/issues/1350)
* **ci:** skip the App-token step on Dependabot in the e2e jobs ([#1353](https://github.com/engram-app/Engram/issues/1353)) ([81045f2](https://github.com/engram-app/Engram/commit/81045f2e6c4379bd2c579f6483e549dbf3e91368))
* **crdt:** fence the checkpoint and rename writers on their row pre-image ([#1360](https://github.com/engram-app/Engram/issues/1360)) ([df03076](https://github.com/engram-app/Engram/commit/df0307692748ab09f41ce27a527d7b1f8c80ed4c))
* **crdt:** gate checkpoints on DEK rotation and fail loud on an unreadable snapshot ([#1351](https://github.com/engram-app/Engram/issues/1351)) ([7e7331a](https://github.com/engram-app/Engram/commit/7e7331a54d7f23b5c29ec0c8cb353dbb94f2a9a0)), closes [#1341](https://github.com/engram-app/Engram/issues/1341)
* **crdt:** never half-migrate a legacy row from a checkpoint ([#1340](https://github.com/engram-app/Engram/issues/1340)) ([36f2fc9](https://github.com/engram-app/Engram/commit/36f2fc9a1df09f9a04119d376c4492a7f84fec94))
* **crdt:** stop repeated marks corrupting open-path timings ([#1338](https://github.com/engram-app/Engram/issues/1338)) ([0f06eff](https://github.com/engram-app/Engram/commit/0f06effe66e097a46f042faaeeeb4bd93d6388a5))
* **crypto:** keep crdt_state in lockstep with dek_version ([#1342](https://github.com/engram-app/Engram/issues/1342)) ([dbeec78](https://github.com/engram-app/Engram/commit/dbeec786b1d48f5cb73a4a27793f28813c943f0d))
* **e2e:** drop setCrdtCreateBatch wiring removed by plugin [#413](https://github.com/engram-app/Engram/issues/413) ([#1368](https://github.com/engram-app/Engram/issues/1368)) ([3161459](https://github.com/engram-app/Engram/commit/3161459cdc70d47a6c893c3e4b442dc7c556de0e))
* **folders:** fail closed when a folder's contents are unreadable ([#1334](https://github.com/engram-app/Engram/issues/1334)) ([b82a920](https://github.com/engram-app/Engram/commit/b82a920b738596b9848d2922967d39e5b8a5a850))
* **links:** RebindNoteLinks.new_for skips nil basename_hmac instead of crashing ([#1370](https://github.com/engram-app/Engram/issues/1370)) ([c9971fe](https://github.com/engram-app/Engram/commit/c9971fe5bed81d4b40522e885e84bbaffc6e77c8)), closes [#1369](https://github.com/engram-app/Engram/issues/1369)
* **notes:** fence the note write on the CRDT snapshot it merged against ([#1356](https://github.com/engram-app/Engram/issues/1356)) ([0b44944](https://github.com/engram-app/Engram/commit/0b44944fbcd55374d37a06dbd71b7a71ae9a6d14))
* **onboarding:** scope request-path tenant reads to their tenant ([#1358](https://github.com/engram-app/Engram/issues/1358)) ([d5ea41d](https://github.com/engram-app/Engram/commit/d5ea41d164de69b5da2ca42c9213f16cae579ab1)), closes [#1354](https://github.com/engram-app/Engram/issues/1354) [#1357](https://github.com/engram-app/Engram/issues/1357)
* **release:** make documented rpc entrypoints callable ([#1343](https://github.com/engram-app/Engram/issues/1343)) ([c62482d](https://github.com/engram-app/Engram/commit/c62482dcb91e8c595c772ed9111607994d1efccc)), closes [#1311](https://github.com/engram-app/Engram/issues/1311)
* **vaults:** reject blank client_id at register ([#1332](https://github.com/engram-app/Engram/issues/1332)) ([478040b](https://github.com/engram-app/Engram/commit/478040b5a0808b47fd49b17fef38e29416463dbc))

## [0.15.0](https://github.com/engram-app/Engram/compare/0.14.0...0.15.0) (2026-08-09)


### Features

* **ci:** split Discord notices into alerts vs announcements ([#1298](https://github.com/engram-app/Engram/issues/1298)) ([597cce6](https://github.com/engram-app/Engram/commit/597cce66ba8bc1d9095287a236e944c16337a8bc))


### Bug Fixes

* **api:** DEK-fault handling on the sync manifest + the missing attachment decrypt span ([#1321](https://github.com/engram-app/Engram/issues/1321)) ([9b8d1bf](https://github.com/engram-app/Engram/commit/9b8d1bf04ce2189e5da64e9c4061f560345d4ef2))
* **api:** return 422 for a blank vault name instead of falling through ([#1329](https://github.com/engram-app/Engram/issues/1329)) ([9edea1e](https://github.com/engram-app/Engram/commit/9edea1ebff28b199d941618569f9b0d6bc4623b8))
* **backfill:** drop self-colliding unique from content-hash backfill ([#1230](https://github.com/engram-app/Engram/issues/1230)) ([#1310](https://github.com/engram-app/Engram/issues/1310)) ([a22c101](https://github.com/engram-app/Engram/commit/a22c10137b97161c8e44c543b9b231bf0e7485d9))
* **frontend:** route onboarding gate off live status, not stale bootstrap ([#1299](https://github.com/engram-app/Engram/issues/1299)) ([135bb31](https://github.com/engram-app/Engram/commit/135bb31b5c56f3d77b6de4d7e1fbe7d42dda15fd))
* **links:** rewrite links on resurrect-rename, not just live relocate ([#1304](https://github.com/engram-app/Engram/issues/1304)) ([3fe3c59](https://github.com/engram-app/Engram/commit/3fe3c596731a5657bbb51cd1a71c70a4b62918a7))
* **mcp:** point resource_documentation at docs that exist ([#1292](https://github.com/engram-app/Engram/issues/1292)) ([d5a0fd4](https://github.com/engram-app/Engram/commit/d5a0fd4b98b10916079ed0aa64aca2e46e3721cc))
* **sync:** flip untagged CRDT client default to "web" ([#1301](https://github.com/engram-app/Engram/issues/1301)) ([#1305](https://github.com/engram-app/Engram/issues/1305)) ([89fe0d8](https://github.com/engram-app/Engram/commit/89fe0d86bc98fbf9973a6bffab098fa8a510ae08)), closes [#648](https://github.com/engram-app/Engram/issues/648)
* **sync:** stop dropping notes whose id belongs to another vault ([#1318](https://github.com/engram-app/Engram/issues/1318)) ([b359e77](https://github.com/engram-app/Engram/commit/b359e77a081ee1c31b46af2cfb29fb51598724aa))
* **sync:** stop the batch create leg reporting an adopt as a create ([#1331](https://github.com/engram-app/Engram/issues/1331)) ([15f01c1](https://github.com/engram-app/Engram/commit/15f01c130ff5363a22694a4d4bf8568171191713))
* **test:** budget crdt_head_property's timeout off its run count ([#1307](https://github.com/engram-app/Engram/issues/1307)) ([1fe6404](https://github.com/engram-app/Engram/commit/1fe6404a6e42bc60c9a181cf008804362f12075c)), closes [#1303](https://github.com/engram-app/Engram/issues/1303)
* **test:** stop asserting a fixed-window limiter never rolls over ([#1300](https://github.com/engram-app/Engram/issues/1300)) ([0d3b5dd](https://github.com/engram-app/Engram/commit/0d3b5dddf1ffb7584bffb35baaf9196add719ff1))
* **web:** stop the note pane flashing, without ever mixing two notes ([#1312](https://github.com/engram-app/Engram/issues/1312)) ([406cded](https://github.com/engram-app/Engram/commit/406cded175d878db83fe1e9f058d35152baa69f2))


### Performance Improvements

* **ci:** move buildx cache to LAN MinIO ([#1286](https://github.com/engram-app/Engram/issues/1286)) ([8f58896](https://github.com/engram-app/Engram/commit/8f5889608de212fb502a91a42d3adad9ad24fd26))
* **web:** instrument the note-open path ([#1317](https://github.com/engram-app/Engram/issues/1317) step 0) ([#1323](https://github.com/engram-app/Engram/issues/1323)) ([f35de19](https://github.com/engram-app/Engram/commit/f35de192d155a1c51349523f0264bb73eb4aac8e))
* **web:** no loading circle on the first note open ([#1324](https://github.com/engram-app/Engram/issues/1324)) ([de88eee](https://github.com/engram-app/Engram/commit/de88eeeb3344977886f26fbbda58aa6539a42a50))
* **web:** one bulk vault-tree read for the sidebar ([#1316](https://github.com/engram-app/Engram/issues/1316)) ([60859f5](https://github.com/engram-app/Engram/commit/60859f5bcc84bc54cf56fc0dff15feaeb19848f1))

## [0.14.0](https://github.com/engram-app/Engram/compare/0.13.0...0.14.0) (2026-08-06)


### Features

* **editor:** Obsidian-style note header, inline title, and Properties block ([#1219](https://github.com/engram-app/Engram/issues/1219)) ([f7415ae](https://github.com/engram-app/Engram/commit/f7415aed60d4f81f304ab586cb4b60e0e2cd962f))
* event-driven link-extract fast path + bind-time rename repair ([#1280](https://github.com/engram-app/Engram/issues/1280)) ([b349787](https://github.com/engram-app/Engram/commit/b34978740b0ea1851c997e4319f2ad10a79243d5))
* **health:** report the build sha so a deploy is observable over HTTP ([#1246](https://github.com/engram-app/Engram/issues/1246)) ([a3eb688](https://github.com/engram-app/Engram/commit/a3eb68839b6844ebd1f1ad3e70dba366f5991a88))
* **observability:** export the fan-out pacer cold-queue gauges ([#1004](https://github.com/engram-app/Engram/issues/1004)) ([#1226](https://github.com/engram-app/Engram/issues/1226)) ([0c42d44](https://github.com/engram-app/Engram/commit/0c42d44d47b3af7e28a9f5397d8b922cabc2bfd6))
* **otel:** name the RLS tenant spans ([#1205](https://github.com/engram-app/Engram/issues/1205)) ([627ae6d](https://github.com/engram-app/Engram/commit/627ae6d9468a415af6edd1cde1a88cb76d82134b))
* server-side wikilink rewrite on rename ([#648](https://github.com/engram-app/Engram/issues/648)) — REST/MCP, web CRDT, and folder origins ([#1240](https://github.com/engram-app/Engram/issues/1240)) ([c2fd9a7](https://github.com/engram-app/Engram/commit/c2fd9a7a5b382b595f031deb9071041ee1f5fd0e))
* **web:** create-on-click for unresolved wikilinks ([#1268](https://github.com/engram-app/Engram/issues/1268)) ([a595a87](https://github.com/engram-app/Engram/commit/a595a87c1243f54628c12e02bfd673899d647572))
* wikilink graph — note_links edges, resolution, backlinks, [[ autocomplete ([#1229](https://github.com/engram-app/Engram/issues/1229)) ([0fb668b](https://github.com/engram-app/Engram/commit/0fb668be60a7c79cf6cfdd524824fd4a7bd8195c))


### Bug Fixes

* **admin:** build invite and reset links from the canonical URL ([#1283](https://github.com/engram-app/Engram/issues/1283)) ([de002b0](https://github.com/engram-app/Engram/commit/de002b0af853cf7e8863c60376e33a55b91a8e6e))
* attachments 422 keys on public fields + reject blank vault names ([#1213](https://github.com/engram-app/Engram/issues/1213)) ([6d75c7d](https://github.com/engram-app/Engram/commit/6d75c7d049eb8110d5f6b191e40176c0bdbb6160))
* **ci:** give prebuild-ci-image the MinIO vars compose parses ([#1277](https://github.com/engram-app/Engram/issues/1277)) ([c0d9837](https://github.com/engram-app/Engram/commit/c0d983760dc01f2494d12f1ef6fcc0bbbebde556)), closes [#1267](https://github.com/engram-app/Engram/issues/1267)
* **ci:** one permanent attachments bucket, so nothing can leak ([#1272](https://github.com/engram-app/Engram/issues/1272)) ([62bdea4](https://github.com/engram-app/Engram/commit/62bdea4ae2c68acd3baf0ef238d2187f0bcc7de8))
* **ci:** stop overriding the MinIO access key with an empty secret ([#1284](https://github.com/engram-app/Engram/issues/1284)) ([22d3775](https://github.com/engram-app/Engram/commit/22d37756723742cd50c8bc8e62ccad9dc3d801d6))
* **crdt:** a checkpoint tick must survive the room exiting under it ([#1285](https://github.com/engram-app/Engram/issues/1285)) ([5ca0d2d](https://github.com/engram-app/Engram/commit/5ca0d2d8b4352bdaf5b47db5422d561e88525a2f))
* **deps:** bandit 1.12.4 patches 3 WebSocket CVEs ([#1271](https://github.com/engram-app/Engram/issues/1271)) ([ceae58b](https://github.com/engram-app/Engram/commit/ceae58bf4e6b0396dcd938466ff27c2bc43ef68f)), closes [#1252](https://github.com/engram-app/Engram/issues/1252)
* **deps:** ceiling req at 0.6.x — 0.7 breaks the ex_aws S3 adapter ([#1256](https://github.com/engram-app/Engram/issues/1256)) ([ab2628b](https://github.com/engram-app/Engram/commit/ab2628bbb389bd3c9516459f018c8781ad8fde12))
* **deps:** req 0.7 rewrote S3 GETs into POSTs ([#1275](https://github.com/engram-app/Engram/issues/1275)) ([7d056f5](https://github.com/engram-app/Engram/commit/7d056f572905c4fd034e8d8759e5a86c079b2344)), closes [#1252](https://github.com/engram-app/Engram/issues/1252)
* **e2e:** attribute delivery-oracle evidence to the receiving device ([#1257](https://github.com/engram-app/Engram/issues/1257)) ([ffdf304](https://github.com/engram-app/Engram/commit/ffdf3040ff6205b056852c6c104ec4af37b5c03d)), closes [#1178](https://github.com/engram-app/Engram/issues/1178)
* **frontend:** dedupe @codemirror/view so minor bumps stop breaking tsc ([#1247](https://github.com/engram-app/Engram/issues/1247)) ([c7b16d2](https://github.com/engram-app/Engram/commit/c7b16d245ce552f6e7af6673ddac0f6e87da222e))
* key vault-name validation errors on the public name field ([#1206](https://github.com/engram-app/Engram/issues/1206)) ([3fe2fa5](https://github.com/engram-app/Engram/commit/3fe2fa5bc98e76b24afeef0cabd458af557c5493))
* **links:** delayed sweep closes the late-index rewrite window ([#1266](https://github.com/engram-app/Engram/issues/1266)) ([0c4da19](https://github.com/engram-app/Engram/commit/0c4da1963515f6723208542d59ad31bfbc63c771))
* **mcp:** comply with RFC 9728 discovery, and make the suite prove it ([#1255](https://github.com/engram-app/Engram/issues/1255)) ([21e7a47](https://github.com/engram-app/Engram/commit/21e7a47eff6600ca5e775df0228bae1aba72f15b))
* **mcp:** gate MCP conformance on every PR, and keep the port in derived URLs ([#1260](https://github.com/engram-app/Engram/issues/1260)) ([d0eb105](https://github.com/engram-app/Engram/commit/d0eb1052f85bf61e325a93f9b48878a3f1f37df6))
* **oauth:** negotiate CIMD metadata instead of policing it ([#1241](https://github.com/engram-app/Engram/issues/1241)) ([2ad2865](https://github.com/engram-app/Engram/commit/2ad28658b57d893c233d7f18275f4e5bb93d1dc1)), closes [#1167](https://github.com/engram-app/Engram/issues/1167)
* **oauth:** stop welding a proxy-supplied :80 onto every advertised URL ([#1278](https://github.com/engram-app/Engram/issues/1278)) ([a8d70b9](https://github.com/engram-app/Engram/commit/a8d70b97a952de80b1fdf27903dcdf9e04333c8b)), closes [#1260](https://github.com/engram-app/Engram/issues/1260)
* **oauth:** verify the badge from the redirect a grant used ([#1207](https://github.com/engram-app/Engram/issues/1207)) ([8a2e71f](https://github.com/engram-app/Engram/commit/8a2e71f5c6e1ac073b0a203c8421de48820f803d))
* **test:** delete the readiness wall-clock assertion, test the wiring instead ([#1214](https://github.com/engram-app/Engram/issues/1214)) ([f9825d5](https://github.com/engram-app/Engram/commit/f9825d544a10a70494c7e5e5f49fbdeaf5d75882))
* **test:** root-cause the two suite-under-load flakes ([#1218](https://github.com/engram-app/Engram/issues/1218)) ([bd0e5f5](https://github.com/engram-app/Engram/commit/bd0e5f50ffca412d2b2f23b94246c4e481379645))
* **ui:** guard the last three clipboard call sites ([#1222](https://github.com/engram-app/Engram/issues/1222)) ([fc38294](https://github.com/engram-app/Engram/commit/fc38294dc140f8af3c695772dcafe546c148bcb9))
* **web:** invalidate sync manifest on note events so [[ autocomplete stays fresh ([#1269](https://github.com/engram-app/Engram/issues/1269)) ([b077935](https://github.com/engram-app/Engram/commit/b077935a25e32d6945623692e89208e4b7589e93))
* **web:** resolve wikilinks via the manifest before the /wiki fallback ([#1273](https://github.com/engram-app/Engram/issues/1273)) ([1d58998](https://github.com/engram-app/Engram/commit/1d58998c953fe45b0e846758796eba948d9975c2))


### Performance Improvements

* **ci:** stop re-running main, and deploy merges to staging ([#1244](https://github.com/engram-app/Engram/issues/1244)) ([209a836](https://github.com/engram-app/Engram/commit/209a836384c62f607130a634f188f898d293474a))

## [0.13.0](https://github.com/engram-app/Engram/compare/0.12.6...0.13.0) (2026-08-02)


### Features

* **connections:** give Devin its brand icon and an onboarding row ([#1197](https://github.com/engram-app/Engram/issues/1197)) ([c29a7f8](https://github.com/engram-app/Engram/commit/c29a7f85aec88c4bd133eb171d0fc14b2629773c))


### Performance Improvements

* batch attachment deletes, folder-rename writes, parallel creates ([#1194](https://github.com/engram-app/Engram/issues/1194)) ([1904e5a](https://github.com/engram-app/Engram/commit/1904e5a0abe25f9756868f170ce69b29c2a7c694))

## [0.12.6](https://github.com/engram-app/Engram/compare/0.12.5...0.12.6) (2026-08-02)


### Bug Fixes

* security & correctness fixes from backend-wide review ([#1188](https://github.com/engram-app/Engram/issues/1188)) ([60748f5](https://github.com/engram-app/Engram/commit/60748f53792c1d442b12d6d8c7ac503354fc3586))
* **telemetry:** correct the profiler's sample rate + stop shipping a TLS cert on every log line ([#1196](https://github.com/engram-app/Engram/issues/1196)) ([728b99d](https://github.com/engram-app/Engram/commit/728b99dc7749a381fb86061b7d11014e160e70b6))

## [0.12.5](https://github.com/engram-app/Engram/compare/0.12.4...0.12.5) (2026-08-02)


### Bug Fixes

* **mcp:** make third-party MCP clients connect and attribute correctly (Cursor 406, Devin + LobeHub) ([#1189](https://github.com/engram-app/Engram/issues/1189)) ([0ae2f6b](https://github.com/engram-app/Engram/commit/0ae2f6b596771855550bcf7a8e7fe57bac727fb8))

## [0.12.4](https://github.com/engram-app/Engram/compare/0.12.3...0.12.4) (2026-08-01)


### Bug Fixes

* **vaults:** promote the next default only after the delete succeeds ([#1187](https://github.com/engram-app/Engram/issues/1187)) ([9f0e07d](https://github.com/engram-app/Engram/commit/9f0e07d203294b68c6809e5cc4a1198e0a6ecb32))
* **web:** re-point a stale persisted vault id at an owned vault ([#1183](https://github.com/engram-app/Engram/issues/1183)) ([923aba2](https://github.com/engram-app/Engram/commit/923aba2a17d4a6d10b0eebeb8a870a377a4ee0e0))

## [0.12.3](https://github.com/engram-app/Engram/compare/0.12.2...0.12.3) (2026-08-01)


### Bug Fixes

* **oauth:** resolve CIMD clients in the consent connection-cap plug ([#1184](https://github.com/engram-app/Engram/issues/1184)) ([a974168](https://github.com/engram-app/Engram/commit/a974168bca530ae33d9c72d1f78638decff6b161)), closes [#1148](https://github.com/engram-app/Engram/issues/1148)

## [0.12.2](https://github.com/engram-app/Engram/compare/0.12.1...0.12.2) (2026-08-01)


### Bug Fixes

* **auth:** stop a self-asserted software_id granting a vendor logo ([#1163](https://github.com/engram-app/Engram/issues/1163)) ([c754e54](https://github.com/engram-app/Engram/commit/c754e54ac12a12816dd8f7a1dc911bafa16cc955)), closes [#1156](https://github.com/engram-app/Engram/issues/1156)
* **ci:** stop two false reds — n1-compat port race and a mis-sized test budget ([#1180](https://github.com/engram-app/Engram/issues/1180)) ([f7500c5](https://github.com/engram-app/Engram/commit/f7500c5f7087f8b24631e16cdc4fe2e297e05208))
* **crdt:** refuse to bind a room when the snapshot fails to decrypt ([#1164](https://github.com/engram-app/Engram/issues/1164)) ([15b8233](https://github.com/engram-app/Engram/commit/15b82335a6a2696533ff080618317b59a7633cee)), closes [#852](https://github.com/engram-app/Engram/issues/852)
* **e2e:** converge folder expansion instead of racing it ([#1179](https://github.com/engram-app/Engram/issues/1179)) ([fa36b17](https://github.com/engram-app/Engram/commit/fa36b174c865d9a604cb52a8b9ba28c2552e4486))
* **logs:** bound the ingest path and delete the dead ClientLog changeset ([#1170](https://github.com/engram-app/Engram/issues/1170)) ([8b627f4](https://github.com/engram-app/Engram/commit/8b627f45e8ae8d2f8329654caf208a1252d3f1f3))
* **oauth:** stop granting vendor identity on unprovable claims (CIMD + software_id deletion) ([#1167](https://github.com/engram-app/Engram/issues/1167)) ([03b2c2f](https://github.com/engram-app/Engram/commit/03b2c2f684035a4722ca43dd358921f8729771b1))
* **onboarding:** give the Antigravity checklist row its docs link ([#1162](https://github.com/engram-app/Engram/issues/1162)) ([d76ada2](https://github.com/engram-app/Engram/commit/d76ada2e701c2c3397993f8c92c9b444f672b368)), closes [#1157](https://github.com/engram-app/Engram/issues/1157)
* **test:** give the Ecto pool headroom over ExUnit's max_cases ([#1161](https://github.com/engram-app/Engram/issues/1161)) ([490895d](https://github.com/engram-app/Engram/commit/490895dcd4f8be4ef6a7a79277a22f062628adce)), closes [#1158](https://github.com/engram-app/Engram/issues/1158)
* **test:** remove the wall-clock race from the API RPS budget test ([#1171](https://github.com/engram-app/Engram/issues/1171)) ([316c305](https://github.com/engram-app/Engram/commit/316c3055d0379ac90cf86c00ee37dfe351ce866f)), closes [#1080](https://github.com/engram-app/Engram/issues/1080) [#936](https://github.com/engram-app/Engram/issues/936)
* **test:** split the readiness resolver guard into arithmetic + a small window ([#1177](https://github.com/engram-app/Engram/issues/1177)) ([c849f53](https://github.com/engram-app/Engram/commit/c849f5387148ae1411c66152e26364b68ebe9eff))
* **web:** make the logout IndexedDB wipe work without indexedDB.databases() ([#1172](https://github.com/engram-app/Engram/issues/1172)) ([84493a6](https://github.com/engram-app/Engram/commit/84493a64717fd932f1c3992ece070256e84da52c))
* **web:** type the raw folders cache as nullable-id, and key on it correctly ([#1169](https://github.com/engram-app/Engram/issues/1169)) ([8044276](https://github.com/engram-app/Engram/commit/8044276e8b30c162cfe2fc679bd83124016c37ae))
* **ws:** bound socket frames and give room shutdown room to flush ([#1165](https://github.com/engram-app/Engram/issues/1165)) ([100f078](https://github.com/engram-app/Engram/commit/100f078f254f3f64f3a0ca728528eccb9cce16ac)), closes [#849](https://github.com/engram-app/Engram/issues/849) [#851](https://github.com/engram-app/Engram/issues/851)

## [0.12.1](https://github.com/engram-app/Engram/compare/0.12.0...0.12.1) (2026-07-31)


### Bug Fixes

* **notes:** append must read the authority, not the stale content facade ([#1168](https://github.com/engram-app/Engram/issues/1168)) ([ff57339](https://github.com/engram-app/Engram/commit/ff57339d84e723d014cb3e72cf45f07800b162c5))

## [0.12.0](https://github.com/engram-app/Engram/compare/0.11.0...0.12.0) (2026-07-31)


### Features

* **logs:** return device_id and conn_id from GET /logs ([#1123](https://github.com/engram-app/Engram/issues/1123)) ([e0dcf30](https://github.com/engram-app/Engram/commit/e0dcf30e502ed419c4c006c02fb2d7b5535f67e2))
* **web:** markdown reference panel, and the editor/reading-mode parity gaps it exposed ([#1142](https://github.com/engram-app/Engram/issues/1142)) ([adaf038](https://github.com/engram-app/Engram/commit/adaf0386d48755378cc92b713354d521cb09f25f))
* **web:** vault-scoped URLs (/:slug/:itemId) + settings as a hash overlay ([#1143](https://github.com/engram-app/Engram/issues/1143)) ([74577ed](https://github.com/engram-app/Engram/commit/74577ed114903a1322f1151912fd11c112212d75))


### Bug Fixes

* **deploy:** close the prod deploy valve + drop the redundant Release-PR dispatch ([#1133](https://github.com/engram-app/Engram/issues/1133)) ([a20086c](https://github.com/engram-app/Engram/commit/a20086ca3ad253bc28c5637c31e6902516688625))
* **oauth:** attribute every MCP connector, not just vendor-hosted ([#1147](https://github.com/engram-app/Engram/issues/1147)) ([bc6d940](https://github.com/engram-app/Engram/commit/bc6d940a2b434ee0cb9ef502bb32adcba4c7203e))
* **sync:** delete broadcasts carry the folder; tree invalidation stops silently no-oping ([#1140](https://github.com/engram-app/Engram/issues/1140)) ([d6ed33d](https://github.com/engram-app/Engram/commit/d6ed33d914a1a977766d12ff5b05835c7f5d56bf))
* **web-crdt:** bound the reconnect + re-handshake retry storm ([#1124](https://github.com/engram-app/Engram/issues/1124)) ([928d62f](https://github.com/engram-app/Engram/commit/928d62f3a8e9a7b3ef6d6e2826979d8ba100c0dc))

## [0.11.0](https://github.com/engram-app/Engram/compare/0.10.0...0.11.0) (2026-07-26)


### Features

* **web:** file-tree overhaul — inline rename, folder actions, theming, and optimistic fixes ([#1121](https://github.com/engram-app/Engram/issues/1121)) ([f28fd03](https://github.com/engram-app/Engram/commit/f28fd032a863b12450a8591757d2c0c2ef3e909b))


### Bug Fixes

* **editor:** render Obsidian callout icons + full alias map ([#1118](https://github.com/engram-app/Engram/issues/1118)) ([1c352db](https://github.com/engram-app/Engram/commit/1c352dbb88e30e1f05408a70fe23fa0b88d76e2d))

## [0.10.0](https://github.com/engram-app/Engram/compare/0.9.0...0.10.0) (2026-07-25)


### Features

* **crdt:** skip markdown seed/projection for structural (.canvas) docs ([#1107](https://github.com/engram-app/Engram/issues/1107)) ([743b51e](https://github.com/engram-app/Engram/commit/743b51e349b1f50823a174422aaa2e794d5d28c1))
* **web:** duplicate note via CRDT genesis (crdt_create_batch) ([#1106](https://github.com/engram-app/Engram/issues/1106)) ([30d045c](https://github.com/engram-app/Engram/commit/30d045c3b8e1fe8b6e978423978fd9afbc5fa06e))
* **web:** durable + acked + bounded CRDT op queue for the SPA ([#1030](https://github.com/engram-app/Engram/issues/1030)) ([#1116](https://github.com/engram-app/Engram/issues/1116)) ([3642252](https://github.com/engram-app/Engram/commit/364225267e2d545360926e96f03cd1cec6137ddd))
* **web:** migrate note create + delete from REST to CRDT ops ([#1102](https://github.com/engram-app/Engram/issues/1102)) ([78c4cc3](https://github.com/engram-app/Engram/commit/78c4cc381d742b89a2e66e283c15ad22247fab91))
* **web:** migrate note rename + move from REST to CRDT (rename-as-move) ([#1105](https://github.com/engram-app/Engram/issues/1105)) ([4c59503](https://github.com/engram-app/Engram/commit/4c5950320789674fbf9889ee8d130b1c34df7be4))


### Bug Fixes

* **ci:** serialize e2e-clerk (E2E_WORKERS default 2 -&gt; 1) for [#355](https://github.com/engram-app/Engram/issues/355) stability ([#1115](https://github.com/engram-app/Engram/issues/1115)) ([012e263](https://github.com/engram-app/Engram/commit/012e263cdab7698aa49d682e3bc800fde7ca1747))
* **crdt:** guard checkpoint get_user raise from escaping terminate/2 (Refs [#983](https://github.com/engram-app/Engram/issues/983)) ([#1117](https://github.com/engram-app/Engram/issues/1117)) ([02cc328](https://github.com/engram-app/Engram/commit/02cc3285a8780ba5de7100369791b8b1ab53bf29))
* **e2e:** central delivery budget (true-breakage bound) ([#1066](https://github.com/engram-app/Engram/issues/1066)) ([33ad117](https://github.com/engram-app/Engram/commit/33ad117409440b24537b5496ae3160204034643d))
* **web:** 3 correctness fixes from reviewing the CRDT-migration PRs ([#1100](https://github.com/engram-app/Engram/issues/1100)/[#1102](https://github.com/engram-app/Engram/issues/1102)/[#1106](https://github.com/engram-app/Engram/issues/1106)) ([#1108](https://github.com/engram-app/Engram/issues/1108)) ([1529557](https://github.com/engram-app/Engram/commit/1529557fce62502ffd22c5846d075357e6d65efc))
* **web:** batch-delete folders/attachments reconcile on onSettled too ([#1109](https://github.com/engram-app/Engram/issues/1109)) ([8ee18a6](https://github.com/engram-app/Engram/commit/8ee18a62fe31807c40aa213e8e00ccedeeb58031))
* **web:** batch-move mutations reconcile on onSettled too ([#1114](https://github.com/engram-app/Engram/issues/1114)) ([7ef62b8](https://github.com/engram-app/Engram/commit/7ef62b80aacf1f4d47354bb0d8716f6015cc4127))
* **web:** drop dead /sync/changes cursor-sync, backfill via socket onOpen ([#1100](https://github.com/engram-app/Engram/issues/1100)) ([dd2bec0](https://github.com/engram-app/Engram/commit/dd2bec0d5af093fdb045973b739e0083c3c724b7))

## [0.9.0](https://github.com/engram-app/Engram/compare/0.8.0...0.9.0) (2026-07-23)


### Features

* **ci:** auto-alert on chronically flaky e2e suites ([#1085](https://github.com/engram-app/Engram/issues/1085)) ([12db097](https://github.com/engram-app/Engram/commit/12db0971086b17100fa12ff6cf37561dc661b285))
* composite {seq,id} cursor for crdt_catchup_since ([#312](https://github.com/engram-app/Engram/issues/312)) ([#1097](https://github.com/engram-app/Engram/issues/1097)) ([644d140](https://github.com/engram-app/Engram/commit/644d1406688e12e70456d036b7add453d504726b))


### Bug Fixes

* **ci:** dispatch release-PR CI, drop dup e2e ([#1090](https://github.com/engram-app/Engram/issues/1090)) ([f7b5a87](https://github.com/engram-app/Engram/commit/f7b5a8748235d317525eae9e4258f1956325b4c3))
* **frontend:** self-healing frontend-promote + shared build config ([#1098](https://github.com/engram-app/Engram/issues/1098)) ([10dc1d9](https://github.com/engram-app/Engram/commit/10dc1d974196952ae3e91766420b55c42163704a))
* gate crdt: channel writes on DEK rotation (T3.7, [#1092](https://github.com/engram-app/Engram/issues/1092)) ([#1095](https://github.com/engram-app/Engram/issues/1095)) ([34d36c8](https://github.com/engram-app/Engram/commit/34d36c892f93528f8d97b08fc9349ae0dbcb82a3))
* seed the room whenever the doc projects an empty body (closes [#1087](https://github.com/engram-app/Engram/issues/1087)) ([#1094](https://github.com/engram-app/Engram/issues/1094)) ([9c7d4b5](https://github.com/engram-app/Engram/commit/9c7d4b53916ec4b54f8e7329054784ad6a82711c))

## [0.8.0](https://github.com/engram-app/Engram/compare/0.7.0...0.8.0) (2026-07-23)


### Features

* **ci:** nightly full-e2e run + flake ledger on ci-ledger branch ([#1078](https://github.com/engram-app/Engram/issues/1078)) ([4533811](https://github.com/engram-app/Engram/commit/4533811d3f81f286b20cdf6621b9508a81dcd51d))
* **deploy:** gate release-v* deploy on the full Obsidian e2e (real-app proof before ship) ([#1077](https://github.com/engram-app/Engram/issues/1077)) ([cbf02f9](https://github.com/engram-app/Engram/commit/cbf02f9d950ce3fc9fede836bb051a11af79e778))
* **e2e:** headless protocol tier — real engine vs real backend, event barriers ([#1074](https://github.com/engram-app/Engram/issues/1074)) ([6ebf615](https://github.com/engram-app/Engram/commit/6ebf6150fa872d2a613a5857cc081995c895eb4f))

## [0.7.0](https://github.com/engram-app/Engram/compare/0.6.0...0.7.0) (2026-07-22)


### Features

* **crdt:** delete the REST /notes/:id/updates transport (Phase E3) ([#1072](https://github.com/engram-app/Engram/issues/1072)) ([778875e](https://github.com/engram-app/Engram/commit/778875e897bc87dd3ec9d788b0698f25ff19dbc5))
* **crdt:** genesis relocates a live id to a new path — rename is one op (Phase E2) ([#1071](https://github.com/engram-app/Engram/issues/1071)) ([fede7fa](https://github.com/engram-app/Engram/commit/fede7fa63f5b4ef1eab19c22e3744d55d375dc35))
* **sync:** manifest rows carry seq + crdt_head; since_seq unchanged short-circuit (Phase E1) ([#1069](https://github.com/engram-app/Engram/issues/1069)) ([51db60e](https://github.com/engram-app/Engram/commit/51db60e012d23378d7c5afe311d05ae15d82ae43))


### Bug Fixes

* **crdt:** stale head after room recreate + head-consistency property ([#1073](https://github.com/engram-app/Engram/issues/1073)) ([4da55ac](https://github.com/engram-app/Engram/commit/4da55ac8de0924975b587d5a5b578c3abce04c6e))

## [0.6.0](https://github.com/engram-app/Engram/compare/0.5.688...0.6.0) (2026-07-22)


### Features

* **accounts:** immediate cascade lifecycle + export pipeline foundation (Gate 1 / [#281](https://github.com/engram-app/Engram/issues/281)) ([#476](https://github.com/engram-app/Engram/issues/476)) ([0019121](https://github.com/engram-app/Engram/commit/001912194f8e1da1327fdf5fef6676bd6971f514))
* add community Discord link ([#1019](https://github.com/engram-app/Engram/issues/1019)) ([1dac7c5](https://github.com/engram-app/Engram/commit/1dac7c56e5043b0c1a7fdd41a2fa2434d701a37d))
* **api-docs:** annotate API Keys + Connections endpoints ([#662](https://github.com/engram-app/Engram/issues/662)) ([b0e441f](https://github.com/engram-app/Engram/commit/b0e441ffba7b7baa4a7ebb8efcf1d23eac12df7d))
* **api-docs:** annotate Attachments, Sync, Embedding, Logs endpoints ([#661](https://github.com/engram-app/Engram/issues/661)) ([3fbf05d](https://github.com/engram-app/Engram/commit/3fbf05d70a875f0a58125f5fa4e2813da8aecc0d))
* **api-docs:** annotate core-content endpoints (Notes/Folders/Search/Tags) ([#657](https://github.com/engram-app/Engram/issues/657)) ([a13c9d9](https://github.com/engram-app/Engram/commit/a13c9d968ee4ea56952da5807a4b21bf89d21db7))
* **api-docs:** annotate Vaults + Account endpoints ([#659](https://github.com/engram-app/Engram/issues/659)) ([0483ab3](https://github.com/engram-app/Engram/commit/0483ab3d52aa1aff714f89462cb4307db80cb715))
* attachment actions (delete/rename/move) + uuid-keyed storage + tombstone convergence ([#631](https://github.com/engram-app/Engram/issues/631)) ([3738d75](https://github.com/engram-app/Engram/commit/3738d75bb83d20b6d00764715975fe62a2f1132c))
* **auth:** gate suspended/deleted accounts off the management plane ([#570](https://github.com/engram-app/Engram/issues/570)) ([6a8c46b](https://github.com/engram-app/Engram/commit/6a8c46b43ab0b2c2cc385bf6a29695f71cc28d38))
* **auth:** style Clerk pages + surface duplicate-signup rejection ([#324](https://github.com/engram-app/Engram/issues/324)) ([0461d4e](https://github.com/engram-app/Engram/commit/0461d4ee9dc77940a576c334bca190416a98fce1))
* **auth:** validate Clerk azp claim against allowlist ([#388](https://github.com/engram-app/Engram/issues/388)) ([#389](https://github.com/engram-app/Engram/issues/389)) ([9960695](https://github.com/engram-app/Engram/commit/99606951e391de2c03dfba56a5be53500d8e9a71))
* **auth:** wire Clerk waitlist mode UI (CLERK_WAITLIST_MODE) ([#390](https://github.com/engram-app/Engram/issues/390)) ([ab499df](https://github.com/engram-app/Engram/commit/ab499df0f54abd140fecd58999f005eb84dc7a2f))
* **backend:** connections page + tier-gated connection caps ([#368](https://github.com/engram-app/Engram/issues/368)) ([24129a2](https://github.com/engram-app/Engram/commit/24129a2944848887c2f2e4123ac14de3a8972e06))
* **billing:** Account Lifecycle Gate 2 — inline cancel + plan-change ([#479](https://github.com/engram-app/Engram/issues/479)) ([#483](https://github.com/engram-app/Engram/issues/483)) ([34fa5c7](https://github.com/engram-app/Engram/commit/34fa5c772a707f99f42f134058ad20f5552e3763))
* **billing:** expose plan_state to plugin over user channel ([#589](https://github.com/engram-app/Engram/issues/589)) ([61baa1d](https://github.com/engram-app/Engram/commit/61baa1dc2435759683dbfaf5c09690970e5579b4))
* **billing:** inline Paddle checkout for onboarding ([#452](https://github.com/engram-app/Engram/issues/452)) ([e2fa66e](https://github.com/engram-app/Engram/commit/e2fa66e8e039e159c0c19d0233646e63d4bf5592))
* **billing:** paddle webhook reliability monitoring ([#244](https://github.com/engram-app/Engram/issues/244)) ([#379](https://github.com/engram-app/Engram/issues/379)) ([1562f10](https://github.com/engram-app/Engram/commit/1562f10f105c8cf4482542d3a2ac11497d0aef9b))
* **billing:** pricing v3 ($7/$14) + annual cadence + drop founder code ([#383](https://github.com/engram-app/Engram/issues/383)) ([4a27916](https://github.com/engram-app/Engram/commit/4a27916563ce092193b8d8c22ccc0372dae0fbba))
* **cache:** share ActivityCache + TermsCache via Valkey when REDIS_URL set ([#330](https://github.com/engram-app/Engram/issues/330)) ([3305661](https://github.com/engram-app/Engram/commit/3305661e185bdb5ba674b6fd900ca77d5f6a79b5))
* **ci:** bake VITE_SENTRY_DSN into prod image + tag Sentry releases on deploy ([#421](https://github.com/engram-app/Engram/issues/421)) ([a231daf](https://github.com/engram-app/Engram/commit/a231daf270b2400ee0193a84157dc216c1213ad3))
* **ci:** cross-repo legal-hash check vs marketing ([#360](https://github.com/engram-app/Engram/issues/360)) ([#692](https://github.com/engram-app/Engram/issues/692)) ([6b1428a](https://github.com/engram-app/Engram/commit/6b1428a626951190fa0e50d22225b2dabbcb5e86))
* **ci:** fine-grained CI skips — per-job gating, --stale unit, targeted e2e (Phases 1-4) ([#803](https://github.com/engram-app/Engram/issues/803)) ([6a04f1d](https://github.com/engram-app/Engram/commit/6a04f1de18479d1849d367619a2acfb159bc8832))
* **ci:** reap orphaned CI Qdrant collections (daily, bundled into e2e-orphans) ([#1041](https://github.com/engram-app/Engram/issues/1041)) ([8eb1786](https://github.com/engram-app/Engram/commit/8eb1786e237e6086af6faa1f1bef76b954d5f202))
* clean rolling deploys — stable cookie + graceful drain + socket reconnect ([#742](https://github.com/engram-app/Engram/issues/742)) ([a20a3ac](https://github.com/engram-app/Engram/commit/a20a3ac43db07cac68ac5f5b7a1120c802cd152b))
* cluster-aware ETS+PubSub rate limiter, delete Redis ([#684](https://github.com/engram-app/Engram/issues/684)) ([26d3967](https://github.com/engram-app/Engram/commit/26d3967e63b0b99788fa2b323a375cdb32ba3ad2))
* **cluster:** cluster-clean deploys — /health/deep join gate + drain-side disconnect after socket drain ([#967](https://github.com/engram-app/Engram/issues/967)) ([0da0ee6](https://github.com/engram-app/Engram/commit/0da0ee683dcb94c2fa60a4af5dd776062526c911))
* consolidated /api/bootstrap + ETS-cached entitlement matrix ([#690](https://github.com/engram-app/Engram/issues/690)) ([6982ef7](https://github.com/engram-app/Engram/commit/6982ef7fafefcd2a0163d94de8f8c9147353dd6b))
* CRDT-native web note editor (purge legacy REST-autosave path) ([#784](https://github.com/engram-app/Engram/issues/784)) ([0709119](https://github.com/engram-app/Engram/commit/0709119b588cbfdbe914e7a02d0e0b257ff03aa4))
* **crdt:** complete CRDT-default — phase-3 removal + delivery-gap fixes ([#775](https://github.com/engram-app/Engram/issues/775)) ([82a52d6](https://github.com/engram-app/Engram/commit/82a52d62438f39b40a03bbf8902d9ce730fb5e88))
* **crdt:** crdt_create genesis frame (bare-row create/resurrect/adopt) ([#1023](https://github.com/engram-app/Engram/issues/1023)) ([d8ceb95](https://github.com/engram-app/Engram/commit/d8ceb9563a6f402ad8676e85e69d9b4cc3faece4))
* **crdt:** deliver external writes to live CRDT clients (gap 3) ([#772](https://github.com/engram-app/Engram/issues/772)) ([a09895d](https://github.com/engram-app/Engram/commit/a09895dddbf7f42c2071738367175aecc8ac2bfa))
* **crdt:** fan out per-note Yjs updates over the vault channel ([#997](https://github.com/engram-app/Engram/issues/997)) ([d01f871](https://github.com/engram-app/Engram/commit/d01f871180ad573ee62ed9c04cf88089237b456d))
* **crdt:** flip CRDT sync on by default (Phase 2) ([#774](https://github.com/engram-app/Engram/issues/774)) ([db6c489](https://github.com/engram-app/Engram/commit/db6c48995d73224aef3c8502f412ad5233134f5a))
* **crdt:** frontmatter as Y.Map — backend (1/3) ([#800](https://github.com/engram-app/Engram/issues/800)) ([6be0755](https://github.com/engram-app/Engram/commit/6be0755c5738a0f54c24ff27ada548cc93b074a6))
* **crdt:** id-keyed doc_id — rename-stable live sync (backend + web) ([#925](https://github.com/engram-app/Engram/issues/925)) ([af447e1](https://github.com/engram-app/Engram/commit/af447e1cbee2c852026b88d245b12779f3e31e32))
* **crdt:** REST Yjs-update transport (Phase 1) ([#990](https://github.com/engram-app/Engram/issues/990)) ([e620365](https://github.com/engram-app/Engram/commit/e620365d897076ce8dae952620fbe1085dca4e1e))
* **crdt:** socket-native delete + catchup channel frames ([#1021](https://github.com/engram-app/Engram/issues/1021)) ([b9d86e5](https://github.com/engram-app/Engram/commit/b9d86e598dca8f631ea39bbafa02e32adaf44cdb))
* **crdt:** socket-native path/rename/folder-rename delivery (pairs plugin [#251](https://github.com/engram-app/Engram/issues/251)) ([#1032](https://github.com/engram-app/Engram/issues/1032)) ([c9e55de](https://github.com/engram-app/Engram/commit/c9e55de66542f189337e79fc067b5d5cbfd2f733))
* **crdt:** v1 CRDT sync backend (Yjs/y_ex, posture C) ([#751](https://github.com/engram-app/Engram/issues/751)) ([f245b5d](https://github.com/engram-app/Engram/commit/f245b5d8330679aa55ea54b91b69fe62b1d4f29f))
* **cutover:** serve app.engram.page from the Worker via route ([#525](https://github.com/engram-app/Engram/issues/525)) ([bdc4471](https://github.com/engram-app/Engram/commit/bdc4471fc649488c7eea8d6065b5108ca01fb19c))
* **deploy:** tag-gated AWS prod deploy via build-ecr + deploy-prod ([#391](https://github.com/engram-app/Engram/issues/391)) ([b31af58](https://github.com/engram-app/Engram/commit/b31af58854278cf23efb0123874c82a2359aadc0))
* **deps:** drop hackney, consolidate HTTP stack on Finch/Req (R1) ([#905](https://github.com/engram-app/Engram/issues/905)) ([d1c655b](https://github.com/engram-app/Engram/commit/d1c655b4437267e2c62613c8d4d662527c53372f))
* **dev:** add Tidewave MCP for runtime app introspection (dev-only) ([#654](https://github.com/engram-app/Engram/issues/654)) ([74ee6cb](https://github.com/engram-app/Engram/commit/74ee6cbbb05f97cf3bd3f9f54309763095e6c422))
* **dev:** honor PORT env in dev endpoint (default 4000) ([#468](https://github.com/engram-app/Engram/issues/468)) ([543ebf2](https://github.com/engram-app/Engram/commit/543ebf2bc48358cd8ef1ea34dab7f67f96f4a1ad))
* **dev:** post-checkout hook hardlinks deps/_build into new worktrees ([#461](https://github.com/engram-app/Engram/issues/461)) ([1ed30cd](https://github.com/engram-app/Engram/commit/1ed30cd01b5975707c2159cd5ffb40d85b1264d7))
* durable Postgres token-bucket daily search cap ([#680](https://github.com/engram-app/Engram/issues/680)) ([5a1383e](https://github.com/engram-app/Engram/commit/5a1383e0ec77104ef04073cd80a3076cba8c7a3d))
* **e2e:** remote-logging delivery oracle + suite-wide client capture ([#909](https://github.com/engram-app/Engram/issues/909)) ([fb8a476](https://github.com/engram-app/Engram/commit/fb8a4766543f4d05d81204f486179dedcc20de4e))
* **email:** brand refresh — tokens, mark, memory-layer footer + welcome v1 ([#352](https://github.com/engram-app/Engram/issues/352)) ([3dedf89](https://github.com/engram-app/Engram/commit/3dedf890197871e0a0b52688640c5c177e748d37))
* **email:** transactional email — templates, broadcast, bounce handling ([#316](https://github.com/engram-app/Engram/issues/316)) ([fc96f95](https://github.com/engram-app/Engram/commit/fc96f95753a4cc4d7043683e91248ada84e2ed78))
* **embed:** settle-debounce notes before embedding ([#737](https://github.com/engram-app/Engram/issues/737)) ([691ebea](https://github.com/engram-app/Engram/commit/691ebeae745c33e13ab8d4fb59e47cc3e9e025e2))
* ExportExpirySweep — purge expired account-export archives ([#877](https://github.com/engram-app/Engram/issues/877)) ([f311990](https://github.com/engram-app/Engram/commit/f31199060c559b71ee5b3a1ca0e05e0b60dd75c1))
* free tier launch ([#276](https://github.com/engram-app/Engram/issues/276) + [#274](https://github.com/engram-app/Engram/issues/274)) ([#502](https://github.com/engram-app/Engram/issues/502)) ([3d954c4](https://github.com/engram-app/Engram/commit/3d954c4106cfec6f52e1ef6abd695319d6bf8ee5))
* frontend eject — HostRewrite + CORS + async config + build split ([#516](https://github.com/engram-app/Engram/issues/516)) ([cb79366](https://github.com/engram-app/Engram/commit/cb79366fe976c9e54192dc9d8d9f8169b8aa5824))
* **frontend:** 410 the dead app.engram.page/api/mcp path via edge Worker ([#529](https://github.com/engram-app/Engram/issues/529)) ([9e49c1e](https://github.com/engram-app/Engram/commit/9e49c1e6ab478ecb0e82925683b7fbf72f570b7f))
* **frontend:** deploy saas SPA to Cloudflare Workers (wrangler, house pattern) ([#519](https://github.com/engram-app/Engram/issues/519)) ([c8dcc3c](https://github.com/engram-app/Engram/commit/c8dcc3c811b61feaf5f0092aaf72538cf90402ca))
* **frontend:** empty folders — wire create buttons (PR B) ([#453](https://github.com/engram-app/Engram/issues/453)) ([12a4f98](https://github.com/engram-app/Engram/commit/12a4f980502f94e5984c026873925ec565d0a66d))
* **frontend:** non-blocking conflict resolution in the note editor ([#580](https://github.com/engram-app/Engram/issues/580)) ([5cdbead](https://github.com/engram-app/Engram/commit/5cdbeadc0f8741efbf0e0cf28a529506196e6767))
* **frontend:** on-brand app crash page ([#704](https://github.com/engram-app/Engram/issues/704)) ([5e113cd](https://github.com/engram-app/Engram/commit/5e113cd62450035b3563afdf1e689d30772c1441))
* **frontend:** replace top header with Obsidian-style sidenav ([#495](https://github.com/engram-app/Engram/issues/495)) ([8fabf4b](https://github.com/engram-app/Engram/commit/8fabf4bc1351428a1af3ec31c67cc1dabc7bab7f))
* **frontend:** wire Sentry React SDK for browser errors ([#420](https://github.com/engram-app/Engram/issues/420)) ([d298255](https://github.com/engram-app/Engram/commit/d298255fa4d6a5bf9660cb779a00ffb8dc31cebf))
* frontmatter resilience: degrade cleanly and surface parse reasons ([#998](https://github.com/engram-app/Engram/issues/998)) ([07dd072](https://github.com/engram-app/Engram/commit/07dd072c523b0e1929645ec09b7ceb8f7f2bddcd))
* **health:** split /api/health/deep + add admin /diagnostics ([#423](https://github.com/engram-app/Engram/issues/423)) ([9129778](https://github.com/engram-app/Engram/commit/912977881ae48427f879a0f15cf390aaf7d586bd))
* jittered reconnect on graceful drain (backend + web) ([#757](https://github.com/engram-app/Engram/issues/757)) ([7341075](https://github.com/engram-app/Engram/commit/734107547506c37bc79c1dd5b893e81571e24767))
* **keyword:** multilingual stemming for the keyword search leg ([#793](https://github.com/engram-app/Engram/issues/793)) ([556daa5](https://github.com/engram-app/Engram/commit/556daa5c9a583c2ed60ed4f3c8b7d058206b6694))
* **legal:** add §5 support/privacy/security SLA to ToS placeholder ([#288](https://github.com/engram-app/Engram/issues/288)) ([7420e13](https://github.com/engram-app/Engram/commit/7420e133573c1eaddb2fb919dfbf4c230e8f885d))
* **legal:** binding-grade ToS/Privacy acceptance (backend + frontend) ([#309](https://github.com/engram-app/Engram/issues/309)) ([7157433](https://github.com/engram-app/Engram/commit/71574330f0d549d53fd782352e9394ec82bd8027))
* **legal:** terms_versions foundation — DB/effective-date-driven re-acceptance (P1) ([#322](https://github.com/engram-app/Engram/issues/322)) ([3283ad0](https://github.com/engram-app/Engram/commit/3283ad00c1231277c82d649553fc2dc7623a0587))
* **logger:** alert+diagnosis-driven logging taxonomy (Phases 1-2) ([#707](https://github.com/engram-app/Engram/issues/707)) ([4796b3d](https://github.com/engram-app/Engram/commit/4796b3dc8d153e536481c3f801bc6bf9a3842b18))
* **mcp:** folder-delete + batch read (Closes [#733](https://github.com/engram-app/Engram/issues/733), Closes [#730](https://github.com/engram-app/Engram/issues/730)) ([#1020](https://github.com/engram-app/Engram/issues/1020)) ([fe8dbe3](https://github.com/engram-app/Engram/commit/fe8dbe34060eefb82100d97e56332c05a3341a25))
* **mcp:** RFC 7591 §2 client metadata — logo_uri/tos_uri/policy_uri ([#282](https://github.com/engram-app/Engram/issues/282)) ([#370](https://github.com/engram-app/Engram/issues/370)) ([8c774b4](https://github.com/engram-app/Engram/commit/8c774b4af07a24134940a9de36d6f52d2aeaccc6))
* **mcp:** search all vaults by default + reach/scope non-default vaults ([#985](https://github.com/engram-app/Engram/issues/985), [#729](https://github.com/engram-app/Engram/issues/729)) ([#992](https://github.com/engram-app/Engram/issues/992)) ([8d073b4](https://github.com/engram-app/Engram/commit/8d073b4f3f52f7f13eb943042bd2eda992c9a384))
* **mix:** engram.index_audit — PG18 skip-scan index cleanup tool ([#583](https://github.com/engram-app/Engram/issues/583)) ([e5c631d](https://github.com/engram-app/Engram/commit/e5c631d0994b265d12c0a56ea33401e43bae8338))
* note editor + folder-tree UX polish and optimistic-update fixes ([#575](https://github.com/engram-app/Engram/issues/575)) ([dbfcf7a](https://github.com/engram-app/Engram/commit/dbfcf7ae0f53820f7073156e3ea1fdc9152f25d5))
* **notes:** empty folders + create endpoint (PR A — backend) ([#446](https://github.com/engram-app/Engram/issues/446)) ([ce3f038](https://github.com/engram-app/Engram/commit/ce3f038f07bc9a471a24031d75748b9bfd7be89e))
* **notes:** extract inline #tags from note body ([#594](https://github.com/engram-app/Engram/issues/594)) ([#697](https://github.com/engram-app/Engram/issues/697)) ([3c7127f](https://github.com/engram-app/Engram/commit/3c7127f91b08698d310545a2337128b4ba473f90))
* **notes:** observability + backfill for invalid-UTF-8-at-rest ([#739](https://github.com/engram-app/Engram/issues/739)) ([#741](https://github.com/engram-app/Engram/issues/741)) ([2645cf3](https://github.com/engram-app/Engram/commit/2645cf377dd07b5bf87894ccf6112941e8a614ab))
* **obs:** attribute socket auth rejections + per-user trace attributes ([#921](https://github.com/engram-app/Engram/issues/921)) ([75f1769](https://github.com/engram-app/Engram/commit/75f17692be93c6a35a9f1078cbc01b033d396e0c))
* **observability:** backend Sentry release tag from RELEASE_SHA env ([#431](https://github.com/engram-app/Engram/issues/431)) ([c0f92d5](https://github.com/engram-app/Engram/commit/c0f92d5f9879b6975f4b66b5988f4243896be099))
* **observability:** Cloudflare Web Analytics beacon + close CSP gap for Sentry ([#425](https://github.com/engram-app/Engram/issues/425)) ([c28c360](https://github.com/engram-app/Engram/commit/c28c3601483ff976b128e970dc17051d8242c3cc))
* **observability:** explicit PostHog events + Clerk/Paddle webhook forwarders (PR8) ([#429](https://github.com/engram-app/Engram/issues/429)) ([b1393f5](https://github.com/engram-app/Engram/commit/b1393f54234832caf3940a64a4ae2b4960aaeed4))
* **observability:** PostHog SDK (frontend + backend) + Clerk identify ([#427](https://github.com/engram-app/Engram/issues/427)) ([3ac3504](https://github.com/engram-app/Engram/commit/3ac350496d28b16d9da1b2d57751bac98e414bf2))
* **observability:** PromEx /metrics endpoint with bearer-auth ([#473](https://github.com/engram-app/Engram/issues/473)) ([86cab0f](https://github.com/engram-app/Engram/commit/86cab0f2ae2a01e24844ba67ce88757a3bd1e953))
* **obs:** live WebSocket count + per-socket RAM gauge ([#490](https://github.com/engram-app/Engram/issues/490)) ([a434382](https://github.com/engram-app/Engram/commit/a434382c21a3c443b83f43300013a3e51be15db1))
* **obs:** log x-amzn-mtls-clientcert-subject in request log ([#505](https://github.com/engram-app/Engram/issues/505)) ([21e78d1](https://github.com/engram-app/Engram/commit/21e78d1c8695732c481b8361ab08f3153642fa60))
* **obs:** PromEx plugin for read-path crypto telemetry ([#533](https://github.com/engram-app/Engram/issues/533)) ([357ab67](https://github.com/engram-app/Engram/commit/357ab675c2fef58461a7cf40df3a4d643ef6ce83))
* **obs:** PromEx plugin for rename-repath telemetry ([#753](https://github.com/engram-app/Engram/issues/753)) ([#756](https://github.com/engram-app/Engram/issues/756)) ([8ab1157](https://github.com/engram-app/Engram/commit/8ab1157c4f9119609d9d002078f6a29bcd6c76c5))
* **obs:** ship continuous BEAM CPU profiles to Grafana Cloud Pyroscope ([#492](https://github.com/engram-app/Engram/issues/492)) ([ec72181](https://github.com/engram-app/Engram/commit/ec721816095bf8d33d7b863580a21f7a690dfb43))
* OKF v0.1 frontmatter first-class fields ([#889](https://github.com/engram-app/Engram/issues/889)) ([c44f68e](https://github.com/engram-app/Engram/commit/c44f68ea577cb8847558d6eb77d65e556d2d03c7))
* **onboarding:** block wizard until vault populated + vault_name hint ([#433](https://github.com/engram-app/Engram/issues/433)) ([5152bf3](https://github.com/engram-app/Engram/commit/5152bf3380e4098e98c065d5ae96ce7f84a70b6a))
* **onboarding:** consolidate checklist into ChecklistWidget with DB-backed dismiss ([#470](https://github.com/engram-app/Engram/issues/470)) ([1bff772](https://github.com/engram-app/Engram/commit/1bff772693236ea40a4411a24b3c1620a401d1fa))
* **onboarding:** tools step + brand-badge catalog ([#430](https://github.com/engram-app/Engram/issues/430)) ([a101c88](https://github.com/engram-app/Engram/commit/a101c883c304715c78b0ea24aed4762c9b7d65ce))
* **otel:** distributed trace beacons — backend endpoint + web SPA legs ([#911](https://github.com/engram-app/Engram/issues/911)) ([431bbfe](https://github.com/engram-app/Engram/commit/431bbfe0a3600fae69977ac58e7d4e556546edf4))
* **otel:** drop health-check + scrape traces at the root sampler ([#988](https://github.com/engram-app/Engram/issues/988)) ([630ca0f](https://github.com/engram-app/Engram/commit/630ca0f44190eece9ccf9bbbe872176156a77e1e))
* **otel:** OpenTelemetry tracing over OTLP/HTTP to Tempo (R2) ([#906](https://github.com/engram-app/Engram/issues/906)) ([c7071fa](https://github.com/engram-app/Engram/commit/c7071fa33c184f4f6b8473dad186e131fc9a4f80))
* **pg18,uuid:** PG18 + UUIDv7 PK rework ([#524](https://github.com/engram-app/Engram/issues/524)) ([cac5ebc](https://github.com/engram-app/Engram/commit/cac5ebcc13e3ec5b0f76c8b6bfc19015276a10b0))
* **promex:** custom subscribers for Voyage / Qdrant / sync / search / MCP (engram-infra[#340](https://github.com/engram-app/Engram/issues/340)) ([#493](https://github.com/engram-app/Engram/issues/493)) ([b9e2f00](https://github.com/engram-app/Engram/commit/b9e2f00eaef2fa694a78a3720807814a60f267c3))
* **pyroscope:** activate BEAM CPU profiling (env knob + self-telemetry) ([#903](https://github.com/engram-app/Engram/issues/903)) ([c40b764](https://github.com/engram-app/Engram/commit/c40b76418c7fa3d2f1f81b80cee1a494db55323e))
* **rate-limiter:** cluster-status gauge (works clustered + standalone) ([#712](https://github.com/engram-app/Engram/issues/712)) ([79488ac](https://github.com/engram-app/Engram/commit/79488ac4af0a69aea62c62a3268bf6ac1890f641))
* **rate-limiter:** telemetry for allow/deny + cross-node sync ([#687](https://github.com/engram-app/Engram/issues/687)) ([#708](https://github.com/engram-app/Engram/issues/708)) ([eca4485](https://github.com/engram-app/Engram/commit/eca448599b254b274a753c90c70394b7e6588bfb))
* refresh-token reuse detection (token families + leeway) ([#341](https://github.com/engram-app/Engram/issues/341)) ([02ffb8f](https://github.com/engram-app/Engram/commit/02ffb8f36da12b1dc89fe3076f7c1435305218fd))
* **release:** split cluster bootstrap from migrations ([#405](https://github.com/engram-app/Engram/issues/405)) ([801c0da](https://github.com/engram-app/Engram/commit/801c0da4c710335985893d4faeb453f77f733c69))
* **release:** strategic deploy pipeline (CF versions + release-please + notes gate + Discord) ([#1022](https://github.com/engram-app/Engram/issues/1022)) ([206278a](https://github.com/engram-app/Engram/commit/206278afe93978060d1017ae7470a1573c17a76e))
* **search:** hybrid keyword + vector search — Qdrant sparse + HMAC ([#610](https://github.com/engram-app/Engram/issues/610)) ([8d1d494](https://github.com/engram-app/Engram/commit/8d1d49429f76e56e731f1afae2b1f05c95834a1e))
* **secrets:** consolidated APP_SECRETS_JSON blob (KMS reduction phase 0) ([#537](https://github.com/engram-app/Engram/issues/537)) ([f930b14](https://github.com/engram-app/Engram/commit/f930b1458629858202bfab6489ab6ac0b50780a3))
* **security:** app-layer rate limit for /api/notes/* (401-loop defense) ([#491](https://github.com/engram-app/Engram/issues/491)) ([00d7f89](https://github.com/engram-app/Engram/commit/00d7f89e3c4c7ed0265498875c81ce5b3c9744fc))
* **selfhost:** canonical docker-compose.yml + .env.example ([#171](https://github.com/engram-app/Engram/issues/171)) ([#295](https://github.com/engram-app/Engram/issues/295)) ([2b51a1c](https://github.com/engram-app/Engram/commit/2b51a1cafe9efd1caf0269f50c2aef03bfa39f66))
* **selfhost:** optional Postgres bytea storage backend ([#297](https://github.com/engram-app/Engram/issues/297)) ([#301](https://github.com/engram-app/Engram/issues/301)) ([28b45d3](https://github.com/engram-app/Engram/commit/28b45d38e0328e1c24aea2b233338a8ce1a1de08))
* **selfhost:** user management + first-run UX ([#350](https://github.com/engram-app/Engram/issues/350)) ([957e736](https://github.com/engram-app/Engram/commit/957e73627c35282b63d595bca698a9b6553c9cb2))
* **settings:** self-host Account tab ([7d0a63a](https://github.com/engram-app/Engram/commit/7d0a63a00b9855e484d4b82d4bfa5c78067bd08e))
* show image/PDF attachments in the web file tree (Phase 1) ([#587](https://github.com/engram-app/Engram/issues/587)) ([6de2bfd](https://github.com/engram-app/Engram/commit/6de2bfd29a435721869e3e85bc2fa654182c6538))
* **socket:** no-auth origin probe socket for post-deploy smoke ([#380](https://github.com/engram-app/Engram/issues/380)) ([f415318](https://github.com/engram-app/Engram/commit/f415318a6b2ed7b7a0e8618792f62a7a7f4a0f8e))
* **spa:** rendered/raw/reading note editor + global route error boundary ([#1033](https://github.com/engram-app/Engram/issues/1033)) ([2b8adec](https://github.com/engram-app/Engram/commit/2b8adec967a9c8ade31e8beb596d7986fb3f228b))
* **sync:** carry decrypted path in CRDT catch-up head map ([#1025](https://github.com/engram-app/Engram/issues/1025)) ([bd7adfd](https://github.com/engram-app/Engram/commit/bd7adfddd30e8f694224ac2a44549cd13c5e3199))
* **sync:** change-log backbone PR A — per-vault seq stamping ([#622](https://github.com/engram-app/Engram/issues/622)) ([2b770e8](https://github.com/engram-app/Engram/commit/2b770e8045ef9ae9db3d6983eb1486636d89195e))
* **sync:** CRDT delivery observability + rerun-safety fixes (test_78, test_49) ([#908](https://github.com/engram-app/Engram/issues/908)) ([4e597b8](https://github.com/engram-app/Engram/commit/4e597b85c5927773a5ec83688555b89adf4606b9))
* **sync:** cursor-pull backend — device cursors + keyset /sync/changes + bootstrap (PR B1) ([#628](https://github.com/engram-app/Engram/issues/628)) ([0ce2aba](https://github.com/engram-app/Engram/commit/0ce2aba725aec5154e6fbc3dad81e79f89e2d7db))
* **sync:** web cursor-pull gap-filler (PR B3) ([#630](https://github.com/engram-app/Engram/issues/630)) ([3e4c0bf](https://github.com/engram-app/Engram/commit/3e4c0bfbb58b44e13d9688a7c6099c6fd5dd275a))
* **telemetry:** declare counters for embed rate-limit events ([#291](https://github.com/engram-app/Engram/issues/291)) ([e81ec9c](https://github.com/engram-app/Engram/commit/e81ec9c3309a2ca8ceb0ed41398d7fbbbe16df8a))
* tiered SearchProfile + MMR diversity dial ([#682](https://github.com/engram-app/Engram/issues/682)) ([50c655f](https://github.com/engram-app/Engram/commit/50c655f59da962150efddd50af64105584817a83))
* tree actions + URL-by-id + Headless Tree migration ([#510](https://github.com/engram-app/Engram/issues/510)) ([c2faabf](https://github.com/engram-app/Engram/commit/c2faabfa3f8f22862d9a28ae0612a6ebe534988d))
* vault management settings — soft-delete, restore, purge, email ([#345](https://github.com/engram-app/Engram/issues/345)) ([181b149](https://github.com/engram-app/Engram/commit/181b14969bb7687b9603bb7bbc4efea8fee9bdcb))
* **voyage:** capture usage.total_tokens for billing telemetry ([#507](https://github.com/engram-app/Engram/issues/507)) ([6843f96](https://github.com/engram-app/Engram/commit/6843f96dba3b75c2ec71341bbb3377e208d919a1))
* **webapp:** move notes/folders into derived folders by path ([#702](https://github.com/engram-app/Engram/issues/702)) ([ab1f6ab](https://github.com/engram-app/Engram/commit/ab1f6abbe8124c0b03c5f67f0509e26d75f2c351))
* **web:** attachment upload (drag-drop + button, billing-gated) ([#647](https://github.com/engram-app/Engram/issues/647)) ([0cd457e](https://github.com/engram-app/Engram/commit/0cd457e06191de63c022d4385fca5893b2495196))
* **web:** editable CRDT frontmatter properties widget ([#810](https://github.com/engram-app/Engram/issues/810)) ([7642b79](https://github.com/engram-app/Engram/commit/7642b79bb14433400ed734bc7a42c41e9ebae6d1))
* **webhooks:** replay idempotency for Paddle + Clerk webhooks ([#566](https://github.com/engram-app/Engram/issues/566)) ([3327877](https://github.com/engram-app/Engram/commit/3327877458628b16ffa918183f1b34b075f23e4c))
* **web:** mobile UI polish (onboarding + viewer) ([#663](https://github.com/engram-app/Engram/issues/663)) ([d4eaa43](https://github.com/engram-app/Engram/commit/d4eaa43c0813840bf26e2764f0491a74ee88cc4a))
* **web:** redirect signed-out users from unknown paths to sign-in ([#722](https://github.com/engram-app/Engram/issues/722)) ([c0aff06](https://github.com/engram-app/Engram/commit/c0aff060b6d14e7201eef96dcb8de7b7b6a545bd))
* wire Sentry SDK for error reporting ([#418](https://github.com/engram-app/Engram/issues/418)) ([74131a1](https://github.com/engram-app/Engram/commit/74131a1ef85c5fbe8ac23923b1a2a6de5f887b9f))
* **ws:** connection tracing + AI diagnosis (backend) ([#901](https://github.com/engram-app/Engram/issues/901)) ([b714ab3](https://github.com/engram-app/Engram/commit/b714ab35b252d4abff7d473d9cd0eba43b5b1577))


### Bug Fixes

* **auth:** disconnect live sockets on revocation/downgrade ([#451](https://github.com/engram-app/Engram/issues/451)) ([3d2b316](https://github.com/engram-app/Engram/commit/3d2b3164dc4cabf777f8d6a8629df2ae9b1b283b))
* **auth:** redirect OAuth-on-waitlist signups to /waitlist instead of hanging ([#413](https://github.com/engram-app/Engram/issues/413)) ([a0e54ed](https://github.com/engram-app/Engram/commit/a0e54edb8b2375ed4fd809cc5f25389109a3de6a))
* **auth:** unstick Clerk post-OAuth redirect on /sign-in ([#411](https://github.com/engram-app/Engram/issues/411)) ([fede39b](https://github.com/engram-app/Engram/commit/fede39b83b1b3ee11f6060846ef21a0c3d8b7b6a))
* **billing:** arm cooldown timer on CHECKOUT_PAYMENT_INITIATED too ([#454](https://github.com/engram-app/Engram/issues/454)) ([2d41ab6](https://github.com/engram-app/Engram/commit/2d41ab6e3b498b96709b1bffe3780ec413f69680))
* **billing:** block plan change during Paddle trial, surface why ([#488](https://github.com/engram-app/Engram/issues/488)) ([b96ba07](https://github.com/engram-app/Engram/commit/b96ba07f92fe2db632a2fb77ced83033dcf485f0))
* **billing:** dismiss Paddle overlay on CHECKOUT_COMPLETED ([#450](https://github.com/engram-app/Engram/issues/450)) ([e248e92](https://github.com/engram-app/Engram/commit/e248e92bac622e002127284986dbe6048c991854))
* **billing:** InactivityCleanup → effective_limit ([#232](https://github.com/engram-app/Engram/issues/232)) ([#369](https://github.com/engram-app/Engram/issues/369)) ([07d7fa9](https://github.com/engram-app/Engram/commit/07d7fa985fc739b4bb6c1cd203765cd8d95d3ad8))
* **billing:** loading spinners + preview error UX ([#486](https://github.com/engram-app/Engram/issues/486)) ([711347a](https://github.com/engram-app/Engram/commit/711347a569f514b5961176a7843346f91b20adf2))
* **billing:** paginate Paddle list on has_more, not next presence ([#723](https://github.com/engram-app/Engram/issues/723)) ([aba15b7](https://github.com/engram-app/Engram/commit/aba15b7f10f1ba12705b2e04f62f98bdd600fdf1))
* **billing:** refresh tier UI after upgrade — invalidate all subscription caches ([#603](https://github.com/engram-app/Engram/issues/603)) ([#693](https://github.com/engram-app/Engram/issues/693)) ([1dadee7](https://github.com/engram-app/Engram/commit/1dadee791a1248071dc854b5b644f9356c47519c))
* **billing:** trial — hide Cancel button when cancel already scheduled ([#489](https://github.com/engram-app/Engram/issues/489)) ([fd90fcb](https://github.com/engram-app/Engram/commit/fd90fcb648277862ed1d6c22c4a1ce202f2a1312))
* **billing:** trial subscriptions grant their paid tier ([#607](https://github.com/engram-app/Engram/issues/607)) ([04b920a](https://github.com/engram-app/Engram/commit/04b920a36009d2df59624d78c6fc6fbc8f38de4a))
* **billing:** TrialNotice canceled-state copy + button style ([#494](https://github.com/engram-app/Engram/issues/494)) ([627cbd9](https://github.com/engram-app/Engram/commit/627cbd9f2d3d94fb7e1221cd34fd90bea1dc6a3b))
* **cache,rate-limiter:** gate :socket_opts on rediss:// scheme ([#497](https://github.com/engram-app/Engram/issues/497)) ([6ca7e53](https://github.com/engram-app/Engram/commit/6ca7e53d0e9630f0157468b45d471aead8b7e4eb))
* **cache,rate-limiter:** wildcard hostname check for ElastiCache/Valkey TLS ([#496](https://github.com/engram-app/Engram/issues/496)) ([f018dc8](https://github.com/engram-app/Engram/commit/f018dc8dce9e9d0fcec3472bfe07c30872307376))
* cascade folder rename/delete/move to attachments + MCP move_attachment ([#725](https://github.com/engram-app/Engram/issues/725)) ([4f65087](https://github.com/engram-app/Engram/commit/4f650872f000eb899cfabe1554f10dab5c4360ce))
* **ci/e2e:** retry reclaimed image build + de-poison test_56 ([#567](https://github.com/engram-app/Engram/issues/567), [#915](https://github.com/engram-app/Engram/issues/915)) ([#922](https://github.com/engram-app/Engram/issues/922)) ([f53c2e5](https://github.com/engram-app/Engram/commit/f53c2e551741f4e5830fde7c126f5e20b9336339))
* **ci:** apply RATE_LIMIT_AUTH_OVERRIDE to clerk e2e stack ([#438](https://github.com/engram-app/Engram/issues/438)) ([66fdc69](https://github.com/engram-app/Engram/commit/66fdc69d06fb4e52f4e59aade4ba1a6053b6783c))
* **ci:** block pngquant-bin postinstall via trustedDependencies ([#981](https://github.com/engram-app/Engram/issues/981)) ([3bbd187](https://github.com/engram-app/Engram/commit/3bbd1872132fd9e70f924a17cd0ccd8d13b67201))
* **ci:** check out e2e/helpers for clerk-orphans reaper ([#598](https://github.com/engram-app/Engram/issues/598)) ([541afba](https://github.com/engram-app/Engram/commit/541afbaa71734929daa9ac6578d333f317ecba8f))
* **ci:** CI override for the pre-auth rate limiter — kills the e2e 429 flake ([#568](https://github.com/engram-app/Engram/issues/568)) ([223673f](https://github.com/engram-app/Engram/commit/223673fb075aa57f0e501f5cae2973e9a89937eb))
* **ci:** coarsen _build cache keys to mix.lock only ([#801](https://github.com/engram-app/Engram/issues/801)) ([9cd6376](https://github.com/engram-app/Engram/commit/9cd637649b827d26bfa053085309d4d91ce4d652))
* **ci:** cold-compile on lockfile change + surface compile errors ([#804](https://github.com/engram-app/Engram/issues/804)) ([aa4564f](https://github.com/engram-app/Engram/commit/aa4564f4acad82ee1be8386deedb2fa9dc9642f4))
* **ci:** compile deps before app on cold _build (prebuild-mix) ([#807](https://github.com/engram-app/Engram/issues/807)) ([1f35ce5](https://github.com/engram-app/Engram/commit/1f35ce588fee5477a57444c9e86309766be47ef7))
* **ci:** correct stale :5000 registry refs to :5001 (engram-infra[#315](https://github.com/engram-app/Engram/issues/315)) ([#578](https://github.com/engram-app/Engram/issues/578)) ([0686b7a](https://github.com/engram-app/Engram/commit/0686b7adebc9e415e15d544b329326da9a22af0f))
* **ci:** deploy-frontend runs when ci is cache-skipped (not just success) ([#526](https://github.com/engram-app/Engram/issues/526)) ([9cef841](https://github.com/engram-app/Engram/commit/9cef8411270c36850aeb0618bdab94de67aaf4b9))
* **ci:** e2e suites silently skipped on main + dispatch ([#1007](https://github.com/engram-app/Engram/issues/1007)) ([df630d6](https://github.com/engram-app/Engram/commit/df630d665dbb89fb6bc244294d2d1033df28749c)), closes [#355](https://github.com/engram-app/Engram/issues/355)
* **ci:** e2e-browser readiness must prove Phoenix, not just Vite ([#964](https://github.com/engram-app/Engram/issues/964)) ([#973](https://github.com/engram-app/Engram/issues/973)) ([828466a](https://github.com/engram-app/Engram/commit/828466a1a7544780fe68db30bb37fc3e2f96131c))
* **ci:** fingerprint root-config gap + sentry-cli install env ([#460](https://github.com/engram-app/Engram/issues/460)) ([19fc7dd](https://github.com/engram-app/Engram/commit/19fc7dd3f1319720366fa07be4a4085b04a4fadf))
* **ci:** harden three CI/e2e flake classes at their roots ([#916](https://github.com/engram-app/Engram/issues/916)) ([94e52fc](https://github.com/engram-app/Engram/commit/94e52fc079b4bd626ae60b5be1fa79c05158c55e))
* **ci:** job-level GH_REPO in release-please — gh cannot infer repo on our runners ([#1062](https://github.com/engram-app/Engram/issues/1062)) ([8fa9f1b](https://github.com/engram-app/Engram/commit/8fa9f1be12c53a63467651d3f1a4653624dea2d9))
* **ci:** make prebuild-ci-image + ci is-full-aware (main runs full) ([#806](https://github.com/engram-app/Engram/issues/806)) ([7066c5b](https://github.com/engram-app/Engram/commit/7066c5b5685a25e9b9e83a9138a5e63ad4c43d2e))
* **ci:** mark Sentry release-tagging non-blocking ([#444](https://github.com/engram-app/Engram/issues/444)) ([#445](https://github.com/engram-app/Engram/issues/445)) ([da9ddd3](https://github.com/engram-app/Engram/commit/da9ddd356856742de7612411e5ae9f9e679b0b43))
* **ci:** move fingerprint marker store to LOCAL_REGISTRY ([#458](https://github.com/engram-app/Engram/issues/458)) ([9d0cc66](https://github.com/engram-app/Engram/commit/9d0cc6690352e6608ec870073011a504c0818263))
* **ci:** phase-label-required false-positives on non-migration PRs ([#718](https://github.com/engram-app/Engram/issues/718)) ([#720](https://github.com/engram-app/Engram/issues/720)) ([2c30ce1](https://github.com/engram-app/Engram/commit/2c30ce16b2dfd177de32f838f6719dd15d4de0bf))
* **ci:** point LOCAL_REGISTRY at LocalCIRegistry :5001 ([#477](https://github.com/engram-app/Engram/issues/477)) ([61a46f1](https://github.com/engram-app/Engram/commit/61a46f13e0edabe4ab6c0726226e5a87ecf3d223))
* **ci:** prebuild-mix full-recompile every run despite exact cache hit ([#923](https://github.com/engram-app/Engram/issues/923)) ([0ed69ad](https://github.com/engram-app/Engram/commit/0ed69adbe6c1854785af152b0c2158505729d34e))
* **ci:** publish prebuilt engram-ci image to registry for cross-runner e2e ([#559](https://github.com/engram-app/Engram/issues/559)) ([99070c5](https://github.com/engram-app/Engram/commit/99070c54454b0bd579d4640ec65b48cab851cf93))
* **ci:** reap orphan Clerk e2e users hourly, not daily ([#562](https://github.com/engram-app/Engram/issues/562)) ([abff30f](https://github.com/engram-app/Engram/commit/abff30ff561e275c889e9404e90a636370f9ba8f))
* **ci:** reconcile deps in prod build RUN so prebuild survives cache prune ([#317](https://github.com/engram-app/Engram/issues/317)) ([e375917](https://github.com/engram-app/Engram/commit/e37591761170dc92d66faa38f49b761f5b2bca23))
* **ci:** replace getsentry/action-release with inline sentry-cli ([#459](https://github.com/engram-app/Engram/issues/459)) ([6461285](https://github.com/engram-app/Engram/commit/64612855342ed7ba8afbd85ef4743bb457ce6d72))
* **ci:** repo-qualify gh in migration-gates and release-notes jobs ([#1052](https://github.com/engram-app/Engram/issues/1052)) ([d800f14](https://github.com/engram-app/Engram/commit/d800f1466fbec9857d30813da6b7eb6c950d6a9e))
* **ci:** restore strict Sentry release-tag step (closes [#444](https://github.com/engram-app/Engram/issues/444)) ([#449](https://github.com/engram-app/Engram/issues/449)) ([c9c1f3e](https://github.com/engram-app/Engram/commit/c9c1f3e897fe4aa6e6c8700c6253fe014adf7877))
* **ci:** run verify on release-please's PR branch ([#1063](https://github.com/engram-app/Engram/issues/1063)) ([cb4b392](https://github.com/engram-app/Engram/commit/cb4b3923edb22342d0d16f8a419f663d5738b3f6))
* **ci:** skip CI workflow on release-v* tag pushes ([#398](https://github.com/engram-app/Engram/issues/398)) ([fed373e](https://github.com/engram-app/Engram/commit/fed373e9e80d2aba53c744d927ea7891b602b73f))
* **ci:** stabilize e2e-clerk suite (CRDT channel limiter override + serialize Obsidian suites) ([#999](https://github.com/engram-app/Engram/issues/999)) ([766bbdb](https://github.com/engram-app/Engram/commit/766bbdb2de81f18e8be2be633f1163f083b8edf8))
* **ci:** use valid base64 fallback for ENCRYPTION_MASTER_KEY in verify.yml ([#506](https://github.com/engram-app/Engram/issues/506)) ([88884bb](https://github.com/engram-app/Engram/commit/88884bbb0aa60b9ddd336fc9a8f8ed564ea1d016))
* **config:** gate rate-limit override on CI, fail-closed saas origins ([#563](https://github.com/engram-app/Engram/issues/563)) ([d2d62ec](https://github.com/engram-app/Engram/commit/d2d62ece6648b2586aed0e39f50bcb17f509726e))
* **config:** gate Resend env block to non-test envs in runtime.exs ([#503](https://github.com/engram-app/Engram/issues/503)) ([ff5c7dd](https://github.com/engram-app/Engram/commit/ff5c7ddc15f1c1c695dd2def5ed2b08707e2045d))
* **connections:** identify Claude (and future clients) by redirect host ([#596](https://github.com/engram-app/Engram/issues/596)) ([c00e938](https://github.com/engram-app/Engram/commit/c00e9387ed31915cb14e626fc147a1173b0c5855))
* **cors:** allow PATCH in preflight allow-methods ([#582](https://github.com/engram-app/Engram/issues/582)) ([c87d883](https://github.com/engram-app/Engram/commit/c87d8837b32a3491d45e5e74e452122d55d6b493))
* **cors:** allow X-Device-Id header in preflight allowlist ([#675](https://github.com/engram-app/Engram/issues/675)) ([313c246](https://github.com/engram-app/Engram/commit/313c246f0bc1b5c78427781e9691cbe463c64d4f))
* **cors:** allow X-Vault-ID header in preflight ([#577](https://github.com/engram-app/Engram/issues/577)) ([4425695](https://github.com/engram-app/Engram/commit/44256958ec35964a2ace5e9fff29b5ef5fe9a14d))
* **crdt:** ack crdt_msg + browser logs/traces + cut Oban trace noise ([#1008](https://github.com/engram-app/Engram/issues/1008)) ([b93a3b9](https://github.com/engram-app/Engram/commit/b93a3b916ed3ea95ee397f61c5cd72ab167d7293))
* **crdt:** announce crdt_doc_ready so device B discovers new notes ([#768](https://github.com/engram-app/Engram/issues/768)) ([a4ee377](https://github.com/engram-app/Engram/commit/a4ee3771b98534e0674c995c8d92decaf3504639))
* **crdt:** announce web-editor edits so obsidian pulls them ([#940](https://github.com/engram-app/Engram/issues/940)) ([83c20f7](https://github.com/engram-app/Engram/commit/83c20f75f8e7b1c8f23fcd257e74ee36cdcd5578))
* **crdt:** bootstrap keeps raced STEP1s, refuses deleted-path resurrect ([#880](https://github.com/engram-app/Engram/issues/880)) ([2d923ab](https://github.com/engram-app/Engram/commit/2d923abbfa2c1666368b74747adfa0aa2239bb98))
* **crdt:** bound unbind-checkpoint fan-out (DB pool exhaustion) ([#984](https://github.com/engram-app/Engram/issues/984)) ([f55aaee](https://github.com/engram-app/Engram/commit/f55aaee5750f2e464e7e509bb03b38d85d015124))
* **crdt:** cheap vault_heads + per-socket room cap (sync memory hardening) ([#995](https://github.com/engram-app/Engram/issues/995)) ([d54901f](https://github.com/engram-app/Engram/commit/d54901f06eeba8b3efb05e72d7e009ff22efaf60))
* **crdt:** guard WS sync channel against state-vector NIF DoS (P0 [#989](https://github.com/engram-app/Engram/issues/989)) ([#993](https://github.com/engram-app/Engram/issues/993)) ([fdf5d7f](https://github.com/engram-app/Engram/commit/fdf5d7f9eec1c74a9fdad30f6f7430267ebfd200))
* **crdt:** loud deliver-out degradation + projection-hash digest gate ([#874](https://github.com/engram-app/Engram/issues/874)) ([11cf0bc](https://github.com/engram-app/Engram/commit/11cf0bc6492e654c564a66394348d69dcd20d37b))
* **crdt:** normalize stray in-body frontmatter into the Y.Map (backend 2/3) ([#818](https://github.com/engram-app/Engram/issues/818)) ([eea4b68](https://github.com/engram-app/Engram/commit/eea4b6841fa5e6a2c9cff9fcacbfd26e93ec066f))
* **crdt:** pace vault-channel fan-out so genesis can't starve live edits ([#1002](https://github.com/engram-app/Engram/issues/1002)) ([#1003](https://github.com/engram-app/Engram/issues/1003)) ([1407355](https://github.com/engram-app/Engram/commit/14073555257fb3a2841ac16bd9559bb5dd58c728))
* **crdt:** Phase 0 — no content write bypasses the CRDT ([#953](https://github.com/engram-app/Engram/issues/953)) ([2ce9d14](https://github.com/engram-app/Engram/commit/2ce9d14d232e3bb736fa54b498bbca4933daf142))
* **crdt:** recover from the SharedDoc observe/auto-exit race ([#770](https://github.com/engram-app/Engram/issues/770)) ([21757c2](https://github.com/engram-app/Engram/commit/21757c2bb1f3cba08eaa4fa4f3ed34da0cf0d8d4))
* **crdt:** reply note_not_found on dropped crdt_msg ([#957](https://github.com/engram-app/Engram/issues/957)) ([7fec8c7](https://github.com/engram-app/Engram/commit/7fec8c7f0083ca0ad682362e4d23b5f6e1fd20bf))
* **crdt:** rooms must not outlive their vault + review hardenings ([#960](https://github.com/engram-app/Engram/issues/960)) ([6e081bc](https://github.com/engram-app/Engram/commit/6e081bce422cc961f0f3537f76a1ca18e17efa55))
* **crdt:** self-bootstrap a note on first CRDT update for an unknown doc ([#767](https://github.com/engram-app/Engram/issues/767)) ([e593bc9](https://github.com/engram-app/Engram/commit/e593bc94e8f95e93cf85b067fe5df7673aa67c7d))
* **crdt:** separate rate-limit bucket for sync handshakes (STEP1/STEP2) ([#947](https://github.com/engram-app/Engram/issues/947)) ([a3ab7f1](https://github.com/engram-app/Engram/commit/a3ab7f1e377a840645ab5edacb1da7aa4dd9237e))
* **crdt:** seq-only fallback read + test naming ([#1059](https://github.com/engram-app/Engram/issues/1059)) ([4c4496d](https://github.com/engram-app/Engram/commit/4c4496d64ccd64cfba1f6d669588d4a84deb145e))
* **crdt:** sync durability hardening wave (audit 2026-07-01) ([#846](https://github.com/engram-app/Engram/issues/846)) ([b857f38](https://github.com/engram-app/Engram/commit/b857f3885f23e0d41a0b4cb32e308f825f42f6ae))
* **crdt:** version-fence the timer checkpoint write ([#902](https://github.com/engram-app/Engram/issues/902) revert gap) ([#907](https://github.com/engram-app/Engram/issues/907)) ([d2055c2](https://github.com/engram-app/Engram/commit/d2055c215277567a0992c3ef9b89c4d681036ff9))
* **crypto:** scrub UTF-8 in decrypted note path at the read boundary ([#802](https://github.com/engram-app/Engram/issues/802)) ([f28d0ae](https://github.com/engram-app/Engram/commit/f28d0aeb212698f84b517a9ecb7fcc551e8a741e))
* **csp,billing:** unblock Sentry+Paddle CSS; surface Paddle error code ([#487](https://github.com/engram-app/Engram/issues/487)) ([6b1b06d](https://github.com/engram-app/Engram/commit/6b1b06d0ccdcd07eaad49c282425cbe87d82d8ca))
* **csp:** derive Clerk custom-domain host from CLERK_ISSUER at request time ([#407](https://github.com/engram-app/Engram/issues/407)) ([988ef79](https://github.com/engram-app/Engram/commit/988ef794233de743ce99c5a444b876946691df11))
* **csp:** whitelist Cloudflare Web Analytics beacon (static.cloudflareinsights.com) ([#409](https://github.com/engram-app/Engram/issues/409)) ([335fc63](https://github.com/engram-app/Engram/commit/335fc63c9045234726a312dec2ff6132da6da720))
* **db:** 2026-06-29 audit findings — RLS guard, indexes, log retention ([#795](https://github.com/engram-app/Engram/issues/795)) ([7ed9277](https://github.com/engram-app/Engram/commit/7ed92777b0cbbd038a9bdf52fcf5eb57f8c712fd))
* **db:** support verify_peer TLS to Postgres (opt-in, default unchanged) ([#572](https://github.com/engram-app/Engram/issues/572)) ([2696704](https://github.com/engram-app/Engram/commit/26967044c8a9341704801febbd9037b777e75c00))
* **db:** UTC-pin three naive-timestamp now() defaults ([#796](https://github.com/engram-app/Engram/issues/796)) ([7c5a6e1](https://github.com/engram-app/Engram/commit/7c5a6e19bf3cc35ee8f03c7a809712df467dda8f)), closes [#792](https://github.com/engram-app/Engram/issues/792)
* **deploy:** clear /tmp/awscli before unzipping (overwrite race) ([#395](https://github.com/engram-app/Engram/issues/395)) ([20f97ec](https://github.com/engram-app/Engram/commit/20f97ec60e8e29de07c4e85c345af89b2c5ae2ef))
* **deploy:** install AWS CLI on self-hosted runner if missing ([#392](https://github.com/engram-app/Engram/issues/392)) ([32ab105](https://github.com/engram-app/Engram/commit/32ab105903f00980ef26ce1635df7fcc92241b18))
* **deploy:** path-based aws-cli check + --update flag ([#397](https://github.com/engram-app/Engram/issues/397)) ([aaa5904](https://github.com/engram-app/Engram/commit/aaa5904ea48efdbb029d127a674afad501e87ba5))
* **deploy:** userspace AWS CLI install (no sudo on runner) ([#394](https://github.com/engram-app/Engram/issues/394)) ([0990752](https://github.com/engram-app/Engram/commit/0990752c40105e2c2f7d77c7f77762aa302b2f87))
* **deps:** migrate Clerk to v6 (Core 3) — patch critical + 3 high CVEs ([#356](https://github.com/engram-app/Engram/issues/356)) ([a805f55](https://github.com/engram-app/Engram/commit/a805f55be6e3fd763b91fb4d6396f3b2f365ee74))
* **deps:** OTP 27.1.2 → 27.3.4.14 — ssl session-ticket VM crash ([#966](https://github.com/engram-app/Engram/issues/966)) ([#974](https://github.com/engram-app/Engram/issues/974)) ([43819ea](https://github.com/engram-app/Engram/commit/43819ea68c1c8751fca0dc3a2d73e920c9d2fa27))
* **drainer:** pause Oban queues local_only on drain ([#748](https://github.com/engram-app/Engram/issues/748)) ([#749](https://github.com/engram-app/Engram/issues/749)) ([488c5b7](https://github.com/engram-app/Engram/commit/488c5b7323bba553ca4c3f00248170d70eea5029))
* e2e-clerk flake classes test_34 + test_84 ([#1015](https://github.com/engram-app/Engram/issues/1015)) ([41d1607](https://github.com/engram-app/Engram/commit/41d1607169c465176484ab5ce0e546dd7c13ba97))
* **e2e/ci:** stabilize e2e-clerk flake storm ([#643](https://github.com/engram-app/Engram/issues/643), [#635](https://github.com/engram-app/Engram/issues/635), [#428](https://github.com/engram-app/Engram/issues/428), [#576](https://github.com/engram-app/Engram/issues/576)) ([#645](https://github.com/engram-app/Engram/issues/645)) ([6419973](https://github.com/engram-app/Engram/commit/6419973cd08c40d9217030e73439b536949fce35))
* **e2e:** age-gate browser setup Clerk cleanup ([#1011](https://github.com/engram-app/Engram/issues/1011)) ([ab2ab83](https://github.com/engram-app/Engram/commit/ab2ab834c880f158c62644c2d52e0ba0c41126ab))
* **e2e:** age-gate worker-0 Clerk sweep so it can't delete live sibling-worker users ([#1039](https://github.com/engram-app/Engram/issues/1039)) ([77ec124](https://github.com/engram-app/Engram/commit/77ec124dc35f80418625969115d51c8d60f84f02))
* **e2e:** clean up every Clerk user a run creates + widen WS idle timeout ([#558](https://github.com/engram-app/Engram/issues/558)) ([#650](https://github.com/engram-app/Engram/issues/650)) ([b76fb51](https://github.com/engram-app/Engram/commit/b76fb511b0705a613a49b2d9278e9e3101dd65cc))
* **e2e:** concentrate Clerk readiness wait into fixture ([#193](https://github.com/engram-app/Engram/issues/193)) ([#415](https://github.com/engram-app/Engram/issues/415)) ([d623f20](https://github.com/engram-app/Engram/commit/d623f2040f0f08b9c7103350ebc8f1119fd0c0df))
* **e2e:** defer os.utime until after Obsidian indexes file (test_70) ([#393](https://github.com/engram-app/Engram/issues/393)) ([3e97bce](https://github.com/engram-app/Engram/commit/3e97bce50501ceb9ed43e2cc6b801ee6dd81aa9d))
* **e2e:** deterministic offline in simulate_offline (kills test_24 flake storm) ([#658](https://github.com/engram-app/Engram/issues/658)) ([1d2b872](https://github.com/engram-app/Engram/commit/1d2b872e1f1c34c5a16bfa437f846d034e3e7a00))
* **e2e:** deterministic test_54 conflict modal (unique paths + polled reads) ([#299](https://github.com/engram-app/Engram/issues/299)) ([a1249f0](https://github.com/engram-app/Engram/commit/a1249f0b43959a9aa53c227d984395621a279050))
* **e2e:** deterministically drain offline queue on restore_online ([#635](https://github.com/engram-app/Engram/issues/635)) ([#636](https://github.com/engram-app/Engram/issues/636)) ([4c23fcb](https://github.com/engram-app/Engram/commit/4c23fcb0c0cca77ba25c59aeda83b6428bb16dbf))
* **e2e:** deterministically seed stale cached stat in test_70 ([#344](https://github.com/engram-app/Engram/issues/344)) ([33dab23](https://github.com/engram-app/Engram/commit/33dab239e8bbfeecca70a74b2857f30786c2ad4d)), closes [#343](https://github.com/engram-app/Engram/issues/343)
* **e2e:** guard note-content wait helpers against 0-byte read race ([#912](https://github.com/engram-app/Engram/issues/912)) ([2fc74d9](https://github.com/engram-app/Engram/commit/2fc74d97d9eff14fb24b4a04700aa1ecc41c62ac))
* **e2e:** harden two frontend e2e flakes at their roots ([#843](https://github.com/engram-app/Engram/issues/843), [#455](https://github.com/engram-app/Engram/issues/455)) ([#920](https://github.com/engram-app/Engram/issues/920)) ([4f412f6](https://github.com/engram-app/Engram/commit/4f412f616b96b1119a63cef43856ced6c2d28a2f))
* **e2e:** isolate offline queue per test ([#635](https://github.com/engram-app/Engram/issues/635)) ([#703](https://github.com/engram-app/Engram/issues/703)) ([f2a854e](https://github.com/engram-app/Engram/commit/f2a854e79cddf2a6a3f15f0604459aed313a035b))
* **e2e:** OAuth identity-rebind ordering + verified restore + channel diagnostic ([#996](https://github.com/engram-app/Engram/issues/996)) ([26c8323](https://github.com/engram-app/Engram/commit/26c8323eca3cae81879deff8810da76197c22294))
* **e2e:** poll for CRDT note content in test_44 instead of racing it ([#1034](https://github.com/engram-app/Engram/issues/1034)) ([ecf950d](https://github.com/engram-app/Engram/commit/ecf950d936ea877ab07fc07a5153823a2e73cf2f))
* **e2e:** reap untagged Playwright Clerk users ([#558](https://github.com/engram-app/Engram/issues/558) class) ([#1010](https://github.com/engram-app/Engram/issues/1010)) ([aa13d06](https://github.com/engram-app/Engram/commit/aa13d06cbe01dbf02a2f7a2cf043fa48d70decd1))
* **e2e:** retry Clerk session-token mint once on stale-session 404 ([#980](https://github.com/engram-app/Engram/issues/980)) ([5279b08](https://github.com/engram-app/Engram/commit/5279b088baf3e828e0c9130d3c41ace39f9f8e11))
* **e2e:** silence both sync-pair instances in test_66 disable ([#910](https://github.com/engram-app/Engram/issues/910)) ([2260a55](https://github.com/engram-app/Engram/commit/2260a5569c5566d2f70e89036a9dede5eb2457e4))
* **e2e:** stabilize e2e suites — serialize suites on runner + Playwright workers cap + resumed-device vault isolation ([#1000](https://github.com/engram-app/Engram/issues/1000)) ([2758b86](https://github.com/engram-app/Engram/commit/2758b8611cf76edeac0c62bbb4fbbdea3274db7e))
* **e2e:** Sync Center/modal UI test updates + Clerk leak fixes ([#586](https://github.com/engram-app/Engram/issues/586)) ([829b13c](https://github.com/engram-app/Engram/commit/829b13c7e8817ae3702448ac006fe101c6d935c3))
* **e2e:** version-agnostic fanout-backstop stubs (coldReceive→catchupViaSocket) ([#1024](https://github.com/engram-app/Engram/issues/1024)) ([e458b56](https://github.com/engram-app/Engram/commit/e458b5630eda5a8cb0c5d706085f1e54dbfdb58f))
* **e2e:** wait on last-written region in test_54 per-hunk assert ([#300](https://github.com/engram-app/Engram/issues/300)) ([7b369ed](https://github.com/engram-app/Engram/commit/7b369ed4866ffc392ffc458ee28dd522cd94fdad))
* **e2e:** wall-clock budget for Clerk session-create retry ([#876](https://github.com/engram-app/Engram/issues/876)) ([c28c266](https://github.com/engram-app/Engram/commit/c28c266e8340f031f9595819c67f7c076e8d927d))
* **email:** point logo at engram.page + drop em dashes from copy ([#781](https://github.com/engram-app/Engram/issues/781)) ([9192cef](https://github.com/engram-app/Engram/commit/9192cef669cf59807de4ea89658238d2e2633cc5))
* **embed:** cap re-billing on permanently-failing notes ([#736](https://github.com/engram-app/Engram/issues/736)) ([8d0d070](https://github.com/engram-app/Engram/commit/8d0d070a406675280a1f18a163ce5626a383ed96))
* **embed:** crash-independent reconcile backoff ([#897](https://github.com/engram-app/Engram/issues/897)) ([#899](https://github.com/engram-app/Engram/issues/899)) ([b8bdebe](https://github.com/engram-app/Engram/commit/b8bdebec2f855b131011357142b72499b07a379d))
* **embed:** defense-in-depth against Voyage rate-limit cascades ([#289](https://github.com/engram-app/Engram/issues/289)) ([d8fdf4f](https://github.com/engram-app/Engram/commit/d8fdf4fdf427a331a9323278044c77a2f63e6479))
* **embed:** retry transient transport errors in the Ollama embedder ([#1040](https://github.com/engram-app/Engram/issues/1040)) ([04f15fd](https://github.com/engram-app/Engram/commit/04f15fd19311613e9a2160c79fc7e74596c3e580))
* **embed:** short cooldown for transient embed failures, not the 6h poison ([#1042](https://github.com/engram-app/Engram/issues/1042)) ([e1d7041](https://github.com/engram-app/Engram/commit/e1d70411ed945d51824689d8743dd971360ce1f7))
* FORCE-RLS migration no-op + idempotent-upsert short-circuit (audit wave) ([#860](https://github.com/engram-app/Engram/issues/860)) ([36f64d1](https://github.com/engram-app/Engram/commit/36f64d15dfc6c5d4192f6821d3f1a31f6a7097c5))
* **frontend:** add security headers + report-only CSP to the SPA origin ([#571](https://github.com/engram-app/Engram/issues/571)) ([9b2dd3c](https://github.com/engram-app/Engram/commit/9b2dd3c6f405459856cce4f26206b8ce0e0af407))
* **frontend:** detect true conflicts by base-range overlap, not node-diff3 flag ([#581](https://github.com/engram-app/Engram/issues/581)) ([843584d](https://github.com/engram-app/Engram/commit/843584d7639aac2ff6b3275a9b3273490121fc0e))
* **frontend:** make bun.lock portable, guard against regression ([#1048](https://github.com/engram-app/Engram/issues/1048)) ([4444dba](https://github.com/engram-app/Engram/commit/4444dba05dac8d20e997c0e1c3b3602d277a2b1b))
* **frontend:** re-auth + reconnect live socket after idle/sleep ([#924](https://github.com/engram-app/Engram/issues/924)) ([2d0c8d3](https://github.com/engram-app/Engram/commit/2d0c8d3b327a95af3e6e4c947320cfbd52803af7))
* **frontend:** self-host web-app file-tree UX — gating, DnD, move-to-root ([#536](https://github.com/engram-app/Engram/issues/536)) ([a193d5e](https://github.com/engram-app/Engram/commit/a193d5efcbecbdfafdb5ed825ef1d288ef68cda4))
* **githooks:** make pre-push version-bump gate path-aware ([#805](https://github.com/engram-app/Engram/issues/805)) ([c8f0c25](https://github.com/engram-app/Engram/commit/c8f0c253a125d13865912fa0b50fd8f4975c9abe))
* **hooks:** skip pre-push when pushing only tag refs ([#396](https://github.com/engram-app/Engram/issues/396)) ([c503cd7](https://github.com/engram-app/Engram/commit/c503cd76f03fa7905a711fb68a731159fa41f957))
* **indexing:** bound Lingua model memory via low_accuracy_mode (OOM crash-loop fix) ([#898](https://github.com/engram-app/Engram/issues/898)) ([5e53bfd](https://github.com/engram-app/Engram/commit/5e53bfd92dade3cba8aeb90fad8d76d820706c97))
* kill two dormant test skips ([#511](https://github.com/engram-app/Engram/issues/511), [#616](https://github.com/engram-app/Engram/issues/616)) ([#642](https://github.com/engram-app/Engram/issues/642)) ([06a5b2e](https://github.com/engram-app/Engram/commit/06a5b2ebe7eb97f42da791a254ac95af9eed0e28))
* **logs:** cap client-reemit severity for alert-noise root causes ([#965](https://github.com/engram-app/Engram/issues/965)) ([87278cd](https://github.com/engram-app/Engram/commit/87278cd1d10ffcb524547b5bbf4481274c2cddce))
* **logs:** error-surfacing pass — attachments + decrypt/billing/sync/RLS/embed/auth ([#584](https://github.com/engram-app/Engram/issues/584)) ([5201580](https://github.com/engram-app/Engram/commit/520158016fcf2c7647bebfcc7484504f65d2e974))
* **mcp-oauth:** OAuth pairing on the ejected mcp.engram.page host ([#527](https://github.com/engram-app/Engram/issues/527)) ([66a0fb2](https://github.com/engram-app/Engram/commit/66a0fb2f99845adc0ec67014317c8f8ae7d832b6))
* **mcp/dcr:** close DCR register impl gaps ([#282](https://github.com/engram-app/Engram/issues/282) items 1-4) ([#293](https://github.com/engram-app/Engram/issues/293)) ([23c73cd](https://github.com/engram-app/Engram/commit/23c73cd6bd25db14bac359704f8542adb6609d6d))
* **mcp:** advertise bare host as canonical RFC 9728 resource on saas mcp_host ([#721](https://github.com/engram-app/Engram/issues/721)) ([312633d](https://github.com/engram-app/Engram/commit/312633d676300439dd6e6a9173a58dd2706c92a8)), closes [#634](https://github.com/engram-app/Engram/issues/634)
* **mcp:** stop trapped tool errors crashing into a 500 ([#797](https://github.com/engram-app/Engram/issues/797)) ([d0f1acb](https://github.com/engram-app/Engram/commit/d0f1acbce5f35c7a576f11747b67ed12b1bdbd47))
* **mcp:** vault dogfooding bugs — set_vault UUID, get_note dedup, block-list tags ([#735](https://github.com/engram-app/Engram/issues/735)) ([d7b178a](https://github.com/engram-app/Engram/commit/d7b178a3788312395f67819825e46b091e75c456)), closes [#724](https://github.com/engram-app/Engram/issues/724) [#731](https://github.com/engram-app/Engram/issues/731) [#732](https://github.com/engram-app/Engram/issues/732)
* **notes:** extract_tags byte-sliced multibyte chars → invalid-UTF-8 tags ([#745](https://github.com/engram-app/Engram/issues/745)) ([509b1aa](https://github.com/engram-app/Engram/commit/509b1aa735502e4973f23db89a0db2485a90069c))
* **oauth:** convert first_ip/last_used_ip from inet to text on prod DBs ([#376](https://github.com/engram-app/Engram/issues/376)) ([3225757](https://github.com/engram-app/Engram/commit/32257573d2b3aa08739bd27697b2fea18150fcd8))
* **oauth:** scope is optional in authorization requests (RFC 6749 §4.1.1) ([#952](https://github.com/engram-app/Engram/issues/952)) ([dec9447](https://github.com/engram-app/Engram/commit/dec9447998bdf9b28dd215b736ece09eadc273a4))
* **oban:** register orphaned cleanup/indexing/default queues ([#705](https://github.com/engram-app/Engram/issues/705)) ([82d6c15](https://github.com/engram-app/Engram/commit/82d6c151dca9353c14f2ad17ed9ebbfad4af47c2))
* **obs:** exempt /metrics from host-rewrite unknown-host 410 ([#564](https://github.com/engram-app/Engram/issues/564)) ([9d3e185](https://github.com/engram-app/Engram/commit/9d3e185dc2b8287fd813a8f7690294bcb4dd967e))
* **onboarding:** bulletproof billing activation ([#440](https://github.com/engram-app/Engram/issues/440)) ([#443](https://github.com/engram-app/Engram/issues/443)) ([2ba4fc8](https://github.com/engram-app/Engram/commit/2ba4fc8111c40e00554c60bf8b9dace5e26489a5))
* **onboarding:** clear React Query cache on local-auth identity change ([#385](https://github.com/engram-app/Engram/issues/385)) ([087c3bb](https://github.com/engram-app/Engram/commit/087c3bb9692e0eb2c81134272577bec09a16f0b0))
* **onboarding:** stop fire-and-forget socket connect from leaking unhandled rejections ([#531](https://github.com/engram-app/Engram/issues/531)) ([#696](https://github.com/engram-app/Engram/issues/696)) ([bd488cb](https://github.com/engram-app/Engram/commit/bd488cb1b231870c46d0857bc7a3bd5cd80d7d84))
* **onboarding:** two cache races causing 'all over the place' signup flow ([#384](https://github.com/engram-app/Engram/issues/384)) ([964252e](https://github.com/engram-app/Engram/commit/964252e72d3e88b3cfdfa8a5091f47c43d4131c6))
* **prod/db:** rename :ssl_opts → :ssl for Postgrex 0.20+ deprecation ([#498](https://github.com/engram-app/Engram/issues/498)) ([409f59d](https://github.com/engram-app/Engram/commit/409f59d6fe623df9209917341d338948bb7accc3))
* **prod:** DATABASE_SSL env toggle for Repo TLS (RDS requires it) ([#404](https://github.com/engram-app/Engram/issues/404)) ([a2cc01f](https://github.com/engram-app/Engram/commit/a2cc01f1df294fb3ca24d73f71aa881864506dd8))
* **qdrant:** create keyword payload indexes in ensure_collection ([#626](https://github.com/engram-app/Engram/issues/626)) ([#683](https://github.com/engram-app/Engram/issues/683)) ([3017252](https://github.com/engram-app/Engram/commit/30172525000c429d99f15d615e2248183bc2721f))
* **rate-limiter:** pass only :url to Hammer.Redis start opts ([#328](https://github.com/engram-app/Engram/issues/328)) ([d98a12b](https://github.com/engram-app/Engram/commit/d98a12bb95f9f510a1bb2a5eb983b024c5e699ee))
* **rate-limit:** trustworthy client IP (CF-Connecting-IP via AOP) + full vault-pipeline coverage ([#560](https://github.com/engram-app/Engram/issues/560)) ([8f7a0e8](https://github.com/engram-app/Engram/commit/8f7a0e89754fba87b15432d8e1114f97bcdce49c))
* **release:** COPY rel/ into builder so clustering env.sh ships ([#710](https://github.com/engram-app/Engram/issues/710)) ([#717](https://github.com/engram-app/Engram/issues/717)) ([a31f083](https://github.com/engram-app/Engram/commit/a31f083e9ef2c3e4359b5107a1754bf576d267ed))
* **release:** fail-loud schema-baseline guard ([#561](https://github.com/engram-app/Engram/issues/561)) ([0f1f94f](https://github.com/engram-app/Engram/commit/0f1f94fedce28f3cbfc66eb6bb56765fb0c74572))
* **release:** self-guarded reset_baseline for PG18/uuidv7 prod cutover ([#528](https://github.com/engram-app/Engram/issues/528)) ([e88f87d](https://github.com/engram-app/Engram/commit/e88f87d5046bb3fbe5dd039d1f38249fcd9f4789))
* **review:** reliability-wave hardening — atomics drop seam, gap-heal boundary, bounded retries ([#1060](https://github.com/engram-app/Engram/issues/1060)) ([eb72f65](https://github.com/engram-app/Engram/commit/eb72f654fc2cb9cc8a6fd61198accfb4f41f1de4))
* **runtime:** use ex_aws default credentials chain on ECS ([#400](https://github.com/engram-app/Engram/issues/400)) ([bdc8ade](https://github.com/engram-app/Engram/commit/bdc8ade0c85e68f0cae7388e7781371e6324be51))
* savepoint concurrent-create races (folder markers + note upserts) → 409 not 500 ([#655](https://github.com/engram-app/Engram/issues/655)) ([53ad7cb](https://github.com/engram-app/Engram/commit/53ad7cbfe2a7854cebe256a0f7f40f4a04e85a58))
* **search:** never 500 on invalid UTF-8 in stored note content ([#727](https://github.com/engram-app/Engram/issues/727)) ([#740](https://github.com/engram-app/Engram/issues/740)) ([4345cda](https://github.com/engram-app/Engram/commit/4345cda02605cde84f3071fd3107c5c1456df61c))
* **security:** single-use OAuth codes, tenant-scoped cleanup/export, DCR caps + hardening ([#556](https://github.com/engram-app/Engram/issues/556)) ([b81553d](https://github.com/engram-app/Engram/commit/b81553d0b809ace0de63312e1d5e26a443be04b9))
* **static:** add favicon.ico to serve browser auto-probe ([#406](https://github.com/engram-app/Engram/issues/406)) ([60210df](https://github.com/engram-app/Engram/commit/60210dfcd29effeb12acfecb57884b0525090b59))
* stop logging successful health-check probes ([#699](https://github.com/engram-app/Engram/issues/699)) ([1b3d4ab](https://github.com/engram-app/Engram/commit/1b3d4abebea23668b1078e060c16c11c0acfe120))
* strip plaintext source_path/folder/tags from Qdrant payloads ([#590](https://github.com/engram-app/Engram/issues/590)) ([#597](https://github.com/engram-app/Engram/issues/597)) ([95a96b2](https://github.com/engram-app/Engram/commit/95a96b2c9e98d81aa5481311e0ec6c1467799cbe))
* sync Clerk primary email on user.updated webhook ([#338](https://github.com/engram-app/Engram/issues/338)) ([b3a62d8](https://github.com/engram-app/Engram/commit/b3a62d8b514f577b76ffa052f8e4c270614efd0b))
* sync correctness under clustering — PG idempotency, seq NOT NULL, pull_changes removal (audit wave 2) ([#866](https://github.com/engram-app/Engram/issues/866)) ([edd110b](https://github.com/engram-app/Engram/commit/edd110b75fee1e23366efd0fd7239297b2dbfd23))
* **sync/web:** folder-delete propagation, resurrection guards, delete-wins convergence ([#987](https://github.com/engram-app/Engram/issues/987)) ([0f69662](https://github.com/engram-app/Engram/commit/0f69662718965d6cdc3fe6456232ab62a6af701e))
* **sync:** drop folder rows from /sync/changes + note id on rename delete broadcasts ([#982](https://github.com/engram-app/Engram/issues/982)) ([0557723](https://github.com/engram-app/Engram/commit/0557723d8113ed0202bc9e2c38ac3842f12e3854))
* **sync:** reject live note_id collisions + un-redact drop logs ([#937](https://github.com/engram-app/Engram/issues/937)) ([c0dc927](https://github.com/engram-app/Engram/commit/c0dc9273b8a24fa56667da76e833090c92d7e91a))
* **sync:** reliability wave — seq gap-heal, checkout-by-SHA, infra circuit breaker, bounded CDP evaluate ([#1058](https://github.com/engram-app/Engram/issues/1058)) ([bc53cfe](https://github.com/engram-app/Engram/commit/bc53cfef9af7a207740f8c8edc5c9e65d76e10d6))
* **sync:** scrub note_changed payload at sync-Channel egress ([#738](https://github.com/engram-app/Engram/issues/738)) ([#785](https://github.com/engram-app/Engram/issues/785)) ([a7fe285](https://github.com/engram-app/Engram/commit/a7fe285ff9b42fdec9b292673c38162fd0966318))
* **sync:** single-note rename tombstone — close offline resurrection gap ([#632](https://github.com/engram-app/Engram/issues/632)) ([c353fe3](https://github.com/engram-app/Engram/commit/c353fe3388fa29b8072405eb614e3250a4a8399a))
* **test:** add getToken to device-link useAuthAdapter mock ([#652](https://github.com/engram-app/Engram/issues/652)) ([4fc8092](https://github.com/engram-app/Engram/commit/4fc809291bd34a753f4d97eab21ab1fd55f010a1))
* **test:** drain VersionCache invalidator broadcast to fix flake ([#456](https://github.com/engram-app/Engram/issues/456)) ([ef04667](https://github.com/engram-app/Engram/commit/ef0466795d3f52f9d1470d9b5cb75ea594cc725d))
* **test:** gate bootstrap admin advisory lock + parallelize 19 files ([#620](https://github.com/engram-app/Engram/issues/620)) ([16cadf0](https://github.com/engram-app/Engram/commit/16cadf0bf863503c2fe6b089f6262755cabbfb71))
* **test:** scope utf8_scrub telemetry handlers to own process ([#754](https://github.com/engram-app/Engram/issues/754)) ([#758](https://github.com/engram-app/Engram/issues/758)) ([8dd3791](https://github.com/engram-app/Engram/commit/8dd37910661dc99cbf75580c2e7c7f706d8d7b75))
* **test:** take load-variable cost out of two timed windows ([#886](https://github.com/engram-app/Engram/issues/886), [#867](https://github.com/engram-app/Engram/issues/867)) ([#919](https://github.com/engram-app/Engram/issues/919)) ([b7101d9](https://github.com/engram-app/Engram/commit/b7101d92f17e29c8b69ab3d678c9f47fb98da5e2))
* unblock staging MCP OAuth — GET/DELETE /api/mcp 405 + per-host discovery metadata ([#340](https://github.com/engram-app/Engram/issues/340)) ([83bb743](https://github.com/engram-app/Engram/commit/83bb74349ad8c8325ecb18b6a1ae2062f30cde08))
* **vaults:** revoke vault-scoped tokens on soft-delete ([#764](https://github.com/engram-app/Engram/issues/764)) ([#787](https://github.com/engram-app/Engram/issues/787)) ([4cc3cb1](https://github.com/engram-app/Engram/commit/4cc3cb190efec379dbbdcb954cac71606efe5c74))
* **web-crdt:** client hardening wave (audit 2026-07-01, wave 3) ([#871](https://github.com/engram-app/Engram/issues/871)) ([594fa10](https://github.com/engram-app/Engram/commit/594fa102c8e6caa1d9060d92f63ac9d8fd5c35de))
* **webapp:** show derived folders missing from the file tree ([#700](https://github.com/engram-app/Engram/issues/700)) ([1ef15d8](https://github.com/engram-app/Engram/commit/1ef15d8e2f84daa9c426beb9ec9e6ae921d9c208))
* **web:** paddle onboarding + settings account UX ([#839](https://github.com/engram-app/Engram/issues/839)) ([6a4006f](https://github.com/engram-app/Engram/commit/6a4006fa687345571c368311dd0a707ddee0cb8b))
* **web:** refresh socket token on connect error, not just wake triggers ([#1018](https://github.com/engram-app/Engram/issues/1018)) ([cc27253](https://github.com/engram-app/Engram/commit/cc27253af17ddf5c1405d06377cc6913cbf76399))
* **web:** SPA viewer updates on remote edit + editor banner ([#277](https://github.com/engram-app/Engram/issues/277)) ([#371](https://github.com/engram-app/Engram/issues/371)) ([ff3d1ea](https://github.com/engram-app/Engram/commit/ff3d1ea23a547b91ff7a41c212d69c91593ecffe))
* **web:** stop onboarding demo vault from poisoning the active vault ([#918](https://github.com/engram-app/Engram/issues/918)) ([1fcc928](https://github.com/engram-app/Engram/commit/1fcc92889b8a5cbf44dcc4d11e1aeb86da9010b0))
* wipe-echo hardening — e2e advanced-sync suite, origin device_id on delete broadcasts, no no-op fanout ([#969](https://github.com/engram-app/Engram/issues/969)) ([bcbc726](https://github.com/engram-app/Engram/commit/bcbc726478bd6223e09d9e60cd6904741a406750))
* **worktree:** stop seeding _build into new worktrees ([#759](https://github.com/engram-app/Engram/issues/759)) ([c6e3750](https://github.com/engram-app/Engram/commit/c6e3750361d2d396c8c3b073c9bc25b165f45980))


### Performance Improvements

* cache onboarding gate verdict + limit override lookups ([#539](https://github.com/engram-app/Engram/issues/539)) ([8182f6c](https://github.com/engram-app/Engram/commit/8182f6c87bae8fad864cc34afeef230d51750ea1))
* **ci:** cache Elixir deps/_build on LAN MinIO via runs-on/cache ([#1013](https://github.com/engram-app/Engram/issues/1013)) ([aee8da8](https://github.com/engram-app/Engram/commit/aee8da8c8e4e0fb8ecd0c80aa8c4248b61e4cfde))
* **ci:** route prebuild-mix to heavy + cheap gates to light ([#1014](https://github.com/engram-app/Engram/issues/1014)) ([7c2ffce](https://github.com/engram-app/Engram/commit/7c2ffce939d6a215b159449ae68be1fa2ce5a81e))
* cut per-request DB round trips (subscription/onboarding/activity/plan caches + notes_cap counter) ([#302](https://github.com/engram-app/Engram/issues/302)) ([3239759](https://github.com/engram-app/Engram/commit/323975951430610b38ae42f780ecec217811fa35))
* **dev:** parallelize pre-push quality checks in two stages ([#463](https://github.com/engram-app/Engram/issues/463)) ([9ce4243](https://github.com/engram-app/Engram/commit/9ce42431d891fa237014d700ef9fe067ac76d3ea))
* **dev:** pre-push fast-path also strips mix.exs version-line change ([#465](https://github.com/engram-app/Engram/issues/465)) ([5524a32](https://github.com/engram-app/Engram/commit/5524a32ca89437f04cfd4baf16423d8762290fb1))
* **dev:** pre-push fast-path skips compile when no .ex changed ([#464](https://github.com/engram-app/Engram/issues/464)) ([69f9d60](https://github.com/engram-app/Engram/commit/69f9d60dc1672cdca72568894a7e81bb1b81aa78))
* embed batch splitting + global reconcile query + Redix pool ([#548](https://github.com/engram-app/Engram/issues/548)) ([98bfb6b](https://github.com/engram-app/Engram/commit/98bfb6bfd8a7680c8fb187ad5176ae6385f83f87))
* **frontend:** cut sign-in critical path (dormant inline-bootstrap flag, app-shell code split, splash, lazy Sentry) ([#842](https://github.com/engram-app/Engram/issues/842)) ([4fa5a6f](https://github.com/engram-app/Engram/commit/4fa5a6f4f2f2980de1adfffb770e0c9e0dd70f18))
* **frontend:** speed up time-to-login on the saas build ([#673](https://github.com/engram-app/Engram/issues/673)) ([9f0dab1](https://github.com/engram-app/Engram/commit/9f0dab134eddb341904fb6b9fd1eb46e0f5ed310))
* halve with_tenant wire overhead + same-tenant re-entrancy ([#549](https://github.com/engram-app/Engram/issues/549)) ([367485d](https://github.com/engram-app/Engram/commit/367485d69d345601bdd8a28c3313b76722528ea3))
* hot-path quick wins — burst index, search fail-fast, avgdl cache, meta rehydration ([#865](https://github.com/engram-app/Engram/issues/865)) ([3c6ffdf](https://github.com/engram-app/Engram/commit/3c6ffdf69de9d91e022f6ffc786c57156886ff43))
* move attachment S3 PUT + cap check out of the row transaction ([#540](https://github.com/engram-app/Engram/issues/540)) ([f95ab0a](https://github.com/engram-app/Engram/commit/f95ab0a2f37eb602e54a97be8f6eea06d535931d))
* periodic sweep for expired idempotency entries ([#546](https://github.com/engram-app/Engram/issues/546)) ([693b014](https://github.com/engram-app/Engram/commit/693b014a298cb400b27b7d32d255fdeb6033e928))
* read-path decrypt batching + telemetry + folder query trims ([#530](https://github.com/engram-app/Engram/issues/530)) ([10cc0f8](https://github.com/engram-app/Engram/commit/10cc0f875cdeb90c6ae81a2692d1d8e30e5b26e9))
* **search:** repath Qdrant points on rename instead of re-embedding ([#746](https://github.com/engram-app/Engram/issues/746)) ([#752](https://github.com/engram-app/Engram/issues/752)) ([236b404](https://github.com/engram-app/Engram/commit/236b4043e58f72fb354996b8d0beb31ab54336e1))
* set-based batch ops, rename crypto scope, DB hygiene (audit wave 3) ([#868](https://github.com/engram-app/Engram/issues/868)) ([cca1cfc](https://github.com/engram-app/Engram/commit/cca1cfcce5e3afed5906a3209f7b01d8f95d1078))
* shared-scan folder cascades + parallel batch decrypt ([#544](https://github.com/engram-app/Engram/issues/544)) ([5330366](https://github.com/engram-app/Engram/commit/53303669fac51d30c2d7cf3d2f2d3ebfed5fed67))
* **telemetry:** drop high-cardinality user_id/vault_id metric tags ([#670](https://github.com/engram-app/Engram/issues/670)) ([2b7fc85](https://github.com/engram-app/Engram/commit/2b7fc85f485c61d9b46126839f61271e5b7d3d2e)), closes [#517](https://github.com/engram-app/Engram/issues/517)
* wave-1 hot-path quick wins (audit remediation) ([#538](https://github.com/engram-app/Engram/issues/538)) ([3f80234](https://github.com/engram-app/Engram/commit/3f802341286fda16e60bb3c67c7347e10b756ff0))
* **web:** coalesce + target WS note_changed invalidations ([#543](https://github.com/engram-app/Engram/issues/543)) ([e4d9c03](https://github.com/engram-app/Engram/commit/e4d9c034634f24e2e16dfd477ac1a6b22e28a9be))
* **web:** route-level code splitting + lazy CodeMirror editor ([#541](https://github.com/engram-app/Engram/issues/541)) ([0954e77](https://github.com/engram-app/Engram/commit/0954e77a834da08b47feb24b01cb9bad6ae042f9))
