<claude-mem-context>
# Memory Context

# [Android-check] recent context, 2026-05-16 11:33am GMT+3

No previous sessions found.
</claude-mem-context>

# Android-checkin yhteinen ydin

Android-check omistaa Windows-checkin, PowerShell-profiilin ja
projektikääreiden myöhemmin käyttämän yhteisen tarkistusytimen. Uutta
ydinlogiikkaa ei kopioida kuluttajiin.

- `tools/ProjectCheckRouting.psm1` omistaa Android-/Windows-projektin
  rakenteisen luokittelun, keskitetyn komentokartan ja validoitujen
  tarkistusasennusten ratkaisemisen. Yksi
  `Resolve-ProjectCheckInstallation` validoi projektityyppikohtaiset
  entrypointit ja backend-moduulit sekä jatkaa rikkinäisen sisaruksen
  jälkeen seuraavaan dokumentoituun fallbackiin.
- `tools/ProjectCheckCore.psm1` on ytimen ohut koostemoduuli.
- `tools/ProjectCheckSafety.psm1` omistaa Android Lintin XML-/SARIF-
  artefaktivalidoinnin, TruffleHogin ennen kirjoitusta tehtävän
  virtasanitoinnin, DeepSecin hyväksyntä-/provider-portin sekä
  salaisuustarkastuksen poikkeus- ja historiapolitiikan.
- `tools/ProjectCheckManifestEngine.psm1` omistaa projektikohtaisen
  `config/android-check.json`-identiteetin, settings-moduulidriftin,
  Gradle-tehtäväkyvykkyyden, build/test-suunnitelmat sekä saman
  ajokontekstin tehtävä- ja tulosvälimuistin. `bc` reitittyy
  `build-check`-vaiheeseen ja `tc` `test-check`-vaiheeseen.
- `tools/core/ProjectCheckResult.psm1` omistaa rakenteiset vaihe- ja
  aggregaattitulokset.
- `tools/core/ControlledProcess.psm1` omistaa kaikki uudet ulkoisten
  prosessien ajot, aikarajat, peruutukset ja lokitettavien arvojen peiton.
- `tools/core/RunLifecycle.psm1` omistaa projektikohtaisen ajolukon,
  staging-alueen, atomisen raporttijulkaisun sekä kestävän
  `.publication-journal.json`-palautuksen.
- `tools/core/ProjectCheckConfiguration.psm1` omistaa deklaratiivisten
  JSON-asetusten, työkalulukon, projektimanifestin ja poikkeusten
  lataamisen ja validoinnin.

Vanha `tools/AndroidProjectChecks.psm1` ja sen julkiset komennot säilyvät
toistaiseksi ennallaan. Kuluttajien migraatio tehdään erillisissä
tehtävissä koostemoduulin kautta.

PowerShell 7 -profiili tuo reititysmoduulin validoidusta Android-check-
juuresta ja välittää yhden rakenteisen reititystuloksen perusteella
Android-komennot `tools/InvokeProjectCheck.ps1`:lle tai Windows-komennot
Windows-checkin entrypointille. Repo-local `tools/<komento>.ps1` ei ole
projektityypin tunniste. Tukematon tai tuntematon reitti on aina
`ERROR/2`, ei onnistunut ohitus.

Android-moduulin rakennemerkkeihin kuuluvat suorat Android-/Kotlin-pluginit,
version catalogin `libs.plugins.android.*`- ja Kotlin-aliasit sekä
projektikohtaiset `.android.*`/`.kotlin.*`-convention-pluginit. Resolverin
regressiotesti ajaa myös kaikki kymmenen ylläpidon kohdeworktreetä.

## Ytimen datavirta

1. Lataa ja validoi `config/tools.lock.json`,
   projektijuuren yhtä projektia kuvaava `config/android-check.json` ja
   `config/check-exceptions.json` ilman PowerShell-koodin suorittamista.
   Projektin identiteetti on manifestin vakaa `projectId`, ei hakemiston nimi.
2. Vertaa manifestin moduuleja `settings.gradle(.kts)`-includeihin ja
   included build -määrittelyihin. `SCOPE_DRIFT/ERROR` estää ajon.
   Manifestissa `derived`-merkityt tehtävät hyväksytään vasta build-kohtaisen
   `tasks --all` -kyvykkyyslistauksen jälkeen. Pääbuild ja jokainen included
   build listataan enintään kerran samassa ajokontekstissa; myös epäonnistunut
   listaus memoisoidaan.
3. Hanki projektikohtainen ajolukko ja kirjoita vain aktiivisen ajon
   `reports/.staging/<runId>/`-hakemistoon.
4. Aja ulkoiset työkalut `Invoke-ControlledProcess`-rajapinnan kautta ja
   tuota rakenteiset vaihekohtaiset tulokset.
5. Validoi artefaktien muoto, tuoreus, työkaluversio ja kattavuus.
   Android Lintissä hyväksy vain nykyisen staging-ajon XML/SARIF ja hylkää
   puuttuva, vanha, rikkinäinen tai osittaisen moduuli-/varianttilaajuuden
   tulos `ERROR/2`:na.
6. Käsittele TruffleHogin stdout ja stderr riveittäin muistissa. Raaka
   `Raw`, `RawV2`, `Redacted` tai alkuperäinen JSONL-rivi ei saa koskaan
   siirtyä tiedostoon tai konsoliin; raporttiin jää vain detectori,
   suhteellinen polku, rivi, vahvistustila, commit ja ajokohtainen
   satunnainen löydöstunniste.
7. Käynnistä DeepSec vain suorasta `ds -AllowExternalAI -Provider <nimi>`
   -pyynnöstä manifestista ratkaistulle lähdekoodilaajuudelle. `ac`, `sc`,
   `sc -Full`, suunnitelmat ja CI eivät sisällä DeepSeciä.
8. Oletus-`ss` tarkastaa vain työpuun. Git-historia tarkastetaan vain
   `ss -History -CommitRange <alue>` -pyynnöllä, ja alue kirjataan
   raporttiin. `debug.credentials.properties` ja
   `app/google-services.json` eivät ole kokonaispoissulkuja; vain
   validoitu, voimassa oleva täsmäpoikkeus voi sallia julkisen Firebase-
   tunnisteen, ei private key-, client secret- tai service account
   -sisältöä.
9. Kirjoita kestävä julkaisujournal ennen flat-tiedostojen atomisia
   kohdevaihtoja. Palauta keskeneräinen julkaisu ajolukon alla seuraavan
   ajon alussa, äläkä poista palautusbackupia epäonnistuneessa rollbackissa.
10. Julkaise valmis ajo `reports/runs/<runId>/`-hakemistoon ja kirjoita
   `reports/latest.json` viimeisenä.

Ytimen regressiotesti on `tests/ProjectCheckCore.Tests.ps1`. Vanhan
käyttäytymisen regressiotesti on `tests/AndroidProjectChecks.Tests.ps1`.
Reitityksen ja oikean PowerShell 7 -profiilin regressiotesti on
`tests/ProjectCheckRouting.Tests.ps1`.
Turvallisuusrajojen käyttäytymistesti on
`tests/ProjectCheckSafety.Tests.ps1`; se käyttää vain testikaksoisia
prosesseja eikä käynnistä oikeita skannereita tai DeepSeciä.
Manifesti-, drift-, capability-, `bc`/`tc`- ja Gradle-suunnitelmien
käyttäytymistesti on `tests/ProjectCheckManifestEngine.Tests.ps1`; se ei
käynnistä oikeaa Gradlea.
