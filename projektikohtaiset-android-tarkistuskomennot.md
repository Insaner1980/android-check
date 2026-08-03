# Projektikohtaiset Android-tarkistuskomennot

**Yhteenveto**

Android-projekteilla on yhteinen komentomalli: `lc` hoitaa normaalin
lint-laadun, `ac` Android-turvatarkistukset, `dc` dependency/supply-chain-
tarkistukset, `ss` secret-scanit, `sc` yhdistetyn security-ajon sekä `bc` ja
`tc` manifestissa määritetyt build- ja testivaiheet. PowerShell-profiilin
keskitetty resolveri ratkaisee ensin Android-projektijuuren ja välittää
komennon Android-checkin yhteiselle entrypointille.

`ac` on nyt PowerShellin oletusalias `Add-Content`:lle. Suunnitelmassa se korvataan käyttäjän pyynnön mukaisesti projektikomennolla; `Add-Content` jää käytettäväksi täydellä nimellä.

**Komennot**

| Komento | Pitkä nimi | Sisältö |
|---|---|---|
| `lc` | `lint-check` | `ktlintCheck`, `:app:detekt`, Android Lint, raportit `reports/ktlint.txt`, `reports/detekt.txt`, `reports/lint.txt`. |
| `ac` | `android-check` | Paikallinen Android-security: projektin Semgrep Android-säännöt ja `mobsfscan`; ei DeepSeciä. |
| `dc` | `dependency-check` | Gradle dependency verification, OSV-Scanner, OWASP Dependency-Check. |
| `ss` | `secret-scan` | Gitleaks + TruffleHog + tarvittaessa Semgrep secrets. |
| `ds` | `deep-sec` | Erillinen DeepSec-ajo vaatii `-AllowExternalAI`-luvan ja providerin. |
| `ms` | `mobsf-scan` | Pelkkä MobSF/mobsfscan Android static scan. |
| `os` | `osv-scan` | Pelkkä OSV-Scanner; projektin paikalliset `.worktrees`, `.deepsec` ja `caches` rajataan pois. |
| `ql` | `codeql-check` | GitHub CodeQL -workflow/status GitHub CLI:n kautta; paikallinen CodeQL vain jos CLI asennetaan myöhemmin. |
| `db` | `dependabot-check` | Tarkistaa/lisää Dependabot-konfiguraation ja näyttää Dependabot-alertit GitHub CLI:llä. |
| `pc` | `pmd-check` | PMD CPD duplicate scan Kotlin/Java-lähteille, raportti `reports/pmd-cpd.txt`. |
| `cs` | `compose-stability` | Skydoves Compose Stability Analyzer `:app:stabilityCheck`, raportti `reports/compose-stability.txt`, kun Gradle-plugin on projektissa käytössä. |
| `cr` | `compose-rules` | mrmans0n compose-rules ktlint/detekt-polkujen kautta, raportit `reports/compose-rules-ktlint.txt` ja `reports/compose-rules-detekt.txt`. |
| `ga` | `google-android-security` | Google Android Security Lints Android Lintin kautta, raportti `reports/google-android-security.txt`. |
| `sc` | `security-check` | Yhdistetty ajo: `dc`, `ss` ja kevyt Semgrep; `-Full` lisää paikallisen `ac`-laajuuden, ei DeepSeciä. |
| `bc` | `build-check` | `config/android-check.json`-manifestin deduplikoidut build-tehtävät; oletusaikaraja 20 min. |
| `tc` | `test-check` | Manifestin deduplikoidut unit test -tehtävät; oletusaikaraja 20 min. |

**Toteutusmuutokset**

- Lisää keskitetty helper-moduuli `C:\Dev\Android-check\tools\AndroidProjectChecks.psm1`, jossa on yhteinen raportointi, työkalun löytymisen tarkistus, Gradle-wrapperin käyttö, `reports/`-polut ja projektin tunnistus.
- `tools/ProjectCheckManifestEngine.psm1` lukee aina projektijuuren yhden
  projektin `config/android-check.json`-manifestin. Vakaa `projectId`, ei
  hakemiston nimi, ratkaisee identiteetin.
- Manifesti ilmoittaa moduulien Gradle-polut ja tyypit, variantit/source
  setit, vaihekohtaiset `declared`/`derived`-tehtävät,
  dependency-konfiguraatiot, skannerilaajuudet, työkalut, ulkoiset palvelut,
  raportit, poikkeusrekisterin, required/optional-säännöt ja timeoutit.
- Moduuleja verrataan `settings.gradle(.kts)`-includeihin. Included buildit
  käsitellään erillisinä `-p <polku>` -Gradle-projekteina. Drift on
  `SCOPE_DRIFT/ERROR`.
- `derived`-tehtävät vaativat build-kohtaisen
  `gradlew tasks --all` -kyvykkyyslistauksen. Pääbuild ja jokainen included
  build listataan oikealla `-p`-polulla enintään kerran samassa
  ajokontekstissa; myös epäonnistunut listaus memoisoidaan. Puuttuva vaadittu
  tehtävä on `TASK_UNAVAILABLE/ERROR`; puuttuva valinnainen vaihe on
  `NOT_APPLICABLE`.
- `bc -PlanOnly` ja `tc -PlanOnly` näyttävät projectId:n, moduulit,
  deduplikoidut tehtävät, capability-tarpeen, työkalut, ulkoiset yhteydet ja
  raporttipolut käynnistämättä Gradlea.
- Lisää jokaiseen projektiin ohuet kaksikirjaimiset wrapperit `tools/lc.ps1`, `tools/ac.ps1`, `tools/dc.ps1`, `tools/ss.ps1`, `tools/ds.ps1`, `tools/ms.ps1`, `tools/os.ps1`, `tools/ql.ps1`, `tools/db.ps1`, `tools/pc.ps1`, `tools/cs.ps1`, `tools/cr.ps1`, `tools/ga.ps1` ja `tools/sc.ps1`, jotka kutsuvat samaa keskitettyä moduulia.
- Päivitä PowerShell-profiiliin funktiot `ac`, `dc`, `ss`, `ds`, `ms`, `os`, `ql`, `db`, `pc`, `cs`, `cr`, `ga` sekä pitkät nimet. Profiili poistaa `Alias:ac`-aliaksen ennen `ac`-funktion luontia.
- Tee `lc`:stä aidosti projektikohtainen lisäämällä jokaiselle aktiiviselle projektille oma `tools/lc.ps1`, jotta komento ei enää putoa fallbackiin.
- Lisää puuttuvat asennusohjeet ja skip-logiikka: jos automaattisesti cachetettava `osv-scanner`, `gitleaks`, `trufflehog` tai PMD ei ratkea, skripti kirjoittaa raporttiin täsmällisen install-komennon; jos `mobsfscan` puuttuu PATHista, se skipataan selkeällä viestillä.
- Päivitä `AGENTS.md` ja `memory/MEMORY.md` jokaisessa projektissa, koska tarkistusvastuut ja kehitystyön komentovirta muuttuvat.

**Projektikohtaiset erot**

- `KnitTools`: `lc` käyttää oikeaa Gradle ktlint-pluginia; `ac` käyttää `config/semgrep/knittools-security.yml`:ää. DeepSec kuuluu vain erilliseen `ds`-komentoon.
- `dBcheck`: `lc` huomioi, että `ktlintCheck` on alias `detekt`-ajolle; `ac` käyttää `config/semgrep/dbcheck-security.yml`:ää. DeepSec kuuluu vain erilliseen `ds`-komentoon.

**Testisuunnitelma**

- PowerShell: `Get-Command ac` palauttaa `Function`, ei `Alias`; `Add-Content` toimii täydellä nimellä.
- Jokaisessa projektissa: `lc -ResolveOnly`, `ac -ResolveOnly`, `dc -ResolveOnly`, `ss -ResolveOnly` palauttavat saman projektijuuren, jossa komento ajettiin.
- Kuiva tarkistus: jokainen komento tukee `-List` tai `-PlanOnly`, joka näyttää ajettavat työkalut ilman skannausta.
- Kevyt ajo: `lc`, `os`, `ss` ja `ms` tuottavat omat raporttitiedostot `reports/`-kansioon tai selkeän skip-rivin puuttuvasta työkalusta.
- Yhdistetty ajo: `sc -Full` ajaa dependency-, secret- ja Android-security-polut järjestyksessä ja lopuksi kirjoittaa yhteenvedon `reports/security-summary.txt`.
- Manifestiajo: kloonin/worktreen hakemiston nimi ei muuta projectId:tä,
  moduulidrift pysäyttää ajon ja saman execution-contextin `bc`/`tc` ei
  käynnistä yhteistä tehtävää kahdesti.

**Oletukset**

`reports/` pysyy gitignoressa. OSV-Scanner, Gitleaks, TruffleHog ja PMD voidaan ladata projektikohtaiseen `.gradle/android-check-tools`-cacheen; muut ulkoiset työkalut näyttävät täsmälliset asennuskomennot. `ac` saa korvata PowerShellin `Add-Content`-aliaksen, koska se oli käyttäjän toivoma Android security -komento.
