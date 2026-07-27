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
   `config/android-check.json` ja `config/check-exceptions.json` ilman
   PowerShell-koodin suorittamista.
2. Hanki projektikohtainen ajolukko ja kirjoita vain aktiivisen ajon
   `reports/.staging/<runId>/`-hakemistoon.
3. Aja ulkoiset työkalut `Invoke-ControlledProcess`-rajapinnan kautta ja
   tuota rakenteiset vaihekohtaiset tulokset.
4. Validoi artefaktien muoto, tuoreus, työkaluversio ja kattavuus.
5. Kirjoita kestävä julkaisujournal ennen flat-tiedostojen atomisia
   kohdevaihtoja. Palauta keskeneräinen julkaisu ajolukon alla seuraavan
   ajon alussa, äläkä poista palautusbackupia epäonnistuneessa rollbackissa.
6. Julkaise valmis ajo `reports/runs/<runId>/`-hakemistoon ja kirjoita
   `reports/latest.json` viimeisenä.

Ytimen regressiotesti on `tests/ProjectCheckCore.Tests.ps1`. Vanhan
käyttäytymisen regressiotesti on `tests/AndroidProjectChecks.Tests.ps1`.
Reitityksen ja oikean PowerShell 7 -profiilin regressiotesti on
`tests/ProjectCheckRouting.Tests.ps1`.
