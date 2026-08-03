# Projektikohtaiset Android-tarkistuskomennot

**Yhteenveto**

Rakennetaan aktiivisille Android-projekteille sama komentomalli: `lc` hoitaa normaalin lint-laadun, `bc` buildin, `tc` testit, `ac` Android-turvatarkistukset, `dc` dependency/supply-chain-tarkistukset, `ss` secret-scanit ja `sc` yhdistetyn security-ajon. Komennot toimivat projektikohtaisesti nykyisestä hakemistosta, koska PowerShell-profiilin resolveri etsii `tools\<komento>.ps1`-skriptejä ylöspäin hakemistopuusta.

`ac` on nyt PowerShellin oletusalias `Add-Content`:lle. Suunnitelmassa se korvataan käyttäjän pyynnön mukaisesti projektikomennolla; `Add-Content` jää käytettäväksi täydellä nimellä.

**Komennot**

| Komento | Pitkä nimi | Sisältö |
|---|---|---|
| `lc` | `lint-check` | `ktlintCheck`, `:app:detekt`, Android Lint, raportit `reports/ktlint.txt`, `reports/detekt.txt`, `reports/lint.txt` ja `reports/input-state.txt`. Ktlint ja detekt suoritetaan samassa `--continue`-Gradle-tehtävägraafissa, mutta niiden tilat johdetaan erillisistä tuoreista koneraporteista. `-Full` käyttää projektin `fullLintTasks`-tehtäviä ja `-Fresh` ajaa ilman taskien tai build cachen uudelleenkäyttöä. |
| `bc` | `build-check` | Projektimanifestissa määritellyt build-tehtävät kaikille pakollisille moduuleille ja included buildeille. |
| `tc` | `test-check` | Projektimanifestissa määritellyt testitehtävät kaikille pakollisille moduuleille ja included buildeille. |
| `ac` | `android-check` | Android-spesifi security: projektin Semgrep Android-säännöt ja `mobsfscan`. DeepSec ei kuulu koontiajoon. |
| `dc` | `dependency-check` | Gradle dependency verification, OSV-Scanner ja OWASP Dependency-Check. Gradle-riippuvuudet tarkistetaan jokaisen pakollisen moduulin deklaroiduille runtime-varianteille sekä pakollisten included buildien eksplisiittisille riippuvuustehtäville; OWASP käyttää projektimanifestin deklaroimia application-buildin taskeja ja raportoi täsmälliset taski- ja konfiguraatiorajaukset. |
| `ss` | `secret-scan` | Yksi perusteellinen ajo: Gitleaks + TruffleHog + Semgrep secrets working treelle sekä Gitleaks + TruffleHog kaikille tavoitettaville Git-refeille. Mukana ovat Git-ignoreen osuvat/generoidut tiedostot, arkistot, enkoodattu sisältö ja TruffleHogin binääriskannaus. |
| `ds` | `deep-sec` | Pelkkä DeepSec: `scan`, `report:custom`, `report`, `revalidate`. Jokainen ajo vaatii ulkoisen AI-palvelun luvan, providerin, täsmällisen datarajauksen, kustannusarvion ja säilytyskäytännön. |
| `ms` | `mobsf-scan` | Pelkkä MobSF/mobsfscan Android static scan. |
| `os` | `osv-scan` | Pelkkä OSV-Scanner; projektin paikalliset `.worktrees`, `.deepsec` ja `caches` rajataan pois. Poikkeukseton tulos julkaistaan `osv.json`-tiedostossa ja projektipoikkeuksilla suodatettu vertailunäkymä `osv-filtered.json`-tiedostossa. |
| `ql` | `codeql-check` | Yksi komento tarkistaa GitHubin oletushaaran CodeQL-ajon ja alertit sekä nykyisen paikallisen Java/Kotlin/Gradle-tiedostosisällön. Jos puhdas HEAD on jo saman varmennetun remote-ajon kattama, paikallista analyysiä ei toisteta; muuten lukittu CodeQL CLI asennetaan tarvittaessa ja analyysi ajetaan paikallisesti. `-CurrentCommit` säilyy legacy-valintana remote-ajon kohdistamiseen. |
| `db` | `dependabot-check` | Tarkistaa/lisää Dependabot-konfiguraation ja hakee kaikki avoimet alertit GitHub CLI:llä. Raportti erottaa koneellisesti puhtaan tyhjän tuloksen, löydökset, nimenomaisesti poistetun alerttipalvelun sekä autentikointi-, käyttöoikeus-, rate limit-, 404- ja vastausvirheet. |
| `pc` | `pmd-check` | PMD CPD duplicate scan Kotlin/Java-lähteille, raportti `reports/pmd-cpd.txt`. |
| `cs` | `compose-stability` | Skydoves Compose Stability Analyzer ajaa kaikki projektimanifestin deklaroidut `stabilityTasks`-tehtävät ja kirjoittaa `reports/compose-stability.txt`; tyhjä lista on `NOT_APPLICABLE`, eikä `stabilityDump` käynnisty implisiittisesti. |
| `cr` | `compose-rules` | mrmans0n compose-rules ktlint/detekt-polkujen kautta. Molemmat pyydetään yhdessä Gradle-ajossa; raportit `reports/compose-rules-ktlint.txt` ja `reports/compose-rules-detekt.txt` ovat saman snapshotin näkymiä. |
| `ga` | `google-android-security` | Google Android Security Lints Android Lintin kautta, raportti `reports/google-android-security.txt`. |
| `sc` | `security-check` | Yhdistetty ajo: `dc`, working tree -rajattu `ss` ja kevyt Semgrep; `-History` lisää secret-historian ja `-Full` lisää `ac`:n. DeepSec tai muu ulkoinen AI ei kuulu kumpaankaan muotoon. |
| `sentry` | `sentry` | Projektin Sentry-konfiguraation ja debug/release-rajan tarkistus; soveltumaton projekti palauttaa `NOT_APPLICABLE`. |

`sonar` käyttää projektin omaa `tools/sonar.ps1`-skriptiä vain niissä projekteissa, joissa SonarQube/SonarCloud on konfiguroitu. KnitToolsin `rs`/`release-surface` ja `rst`/`release-surface-test` ovat tarkoituksella vain KnitToolsissa.

`ss` sisältää Git-historian aina, joten käyttäjän ei tarvitse muistaa erillistä valintaa. `-History` säilyy `sc`:n opt-in-valintana ja taaksepäin yhteensopivana `ss`:llä. Gitleaks- ja TruffleHog-historia-ajot julkaisevat vain redaktoitua metadataa tiedostoihin `reports/gitleaks-history.*` ja `reports/trufflehog-history.*`; raakasecret-kenttiä ei säilytetä.

`-PlanOnly` näyttää nämä rajaukset ennen ajoa. Se on auktoritatiivinen tapa tarkistaa, mitä kyseinen entrypoint tekisi nykyisen projektin `config/android-check.json`-manifestilla.

**Toteutusmuutokset**

- Lisää keskitetty helper-moduuli `C:\Dev\Android-check\tools\AndroidProjectChecks.psm1`, jossa on yhteinen raportointi, työkalun löytymisen tarkistus, Gradle-wrapperin käyttö, `reports/`-polut ja projektin tunnistus.
- Julkaistavat raportit käyttävät projektitunnistetta ja suhteellista `Scope root: .` -polkua. Paikalliset absoluuttiset polut suodatetaan oletuksena; vain paikalliseen vianhakuun tarkoitettu `ANDROID_CHECK_INCLUDE_LOCAL_PATHS=true` palauttaa ne näkyviin.
- OSV-raportti vertaa poikkeuksetonta ja projektipoikkeuksilla suodatettua JSON-tulosta. Täsmällinen `IgnoredVulns`-poistuma voidaan hyväksyä ei-estäväksi, mutta `PackageOverrides`-säännön piilottama löydös pysyy estävänä ja näkyy sekä yhteenvedossa että löydöslistassa.
- Lisää jokaiseen projektiin ohuet wrapperit `tools/lc.ps1`, `tools/bc.ps1`, `tools/tc.ps1`, `tools/ac.ps1`, `tools/dc.ps1`, `tools/ss.ps1`, `tools/ds.ps1`, `tools/ms.ps1`, `tools/os.ps1`, `tools/ql.ps1`, `tools/db.ps1`, `tools/pc.ps1`, `tools/cs.ps1`, `tools/cr.ps1`, `tools/ga.ps1`, `tools/sc.ps1` ja `tools/sentry.ps1`, jotka kutsuvat samaa keskitettyä moduulia. `os.ps1` välittää oman projektijuurensa eksplisiittisesti, jotta tarkistuskohde ei riipu kutsujan nykyhakemistosta.
- Paikallinen CodeQL CLI käynnistyy automaattisesti julkisessa GitHub-repossa tai onnistuneen remote-CodeQL-ajon perusteella. GitHub Code Security -lisensoidun yksityisrepon konekohtainen opt-in on `ANDROID_CHECK_CODEQL_LICENSED_USE=1`; ilman käyttöoikeustodistetta `ql` palauttaa `ERROR/2` ennen bundlen asennusta tai välimuistin käyttöä.
- Päivitä PowerShell-profiiliin näiden komentojen lyhyet ja pitkät nimet. Profiili poistaa `Alias:ac`-aliaksen ennen `ac`-funktion luontia.
- Tee `lc`:stä aidosti projektikohtainen lisäämällä jokaiselle aktiiviselle projektille oma `tools/lc.ps1`, jotta komento ei enää putoa fallbackiin.
- Lukitse ulkoiset tyokalut tiedostoon `config/tools.lock.json`. Tavallinen tarkistusajo ei lataa tai asenna tyokaluja, vaan puuttuva tai vaaranversion tyokalu tuottaa teknisen virheen. Erillinen `tools/Install-AndroidCheckTools.ps1` näyttää oletuksena vain asennussuunnitelman.
- Validoi `settings.gradle(.kts)`-tiedostojen `includeBuild`-deklaroinnit manifestin `includedBuilds`-luetteloa vasten. Pakollisille erillisbuild-juurille määritellään omat lähde-, riippuvuus-, build- ja testitehtävät tai perusteltu poissulku.
- Julkaise tarkistukset ajokohtaisina `reports/runs/<runId>`-sukupolvina. Manifesti sitoo jokaisen tuloksen nykyajon raporttiin ja SHA-256:een; yhteensopivuustiedostot vaihtuvat rollback-transaktiona ja `latest.json` vasta viimeisenä.
- `lc` tallentaa run-manifestiin Git- ja lint-input-sormenjäljet ennen ja jälkeen ajon, erottaa aktiiviset löydökset, baseline-merkinnät ja työkaluketjudiagnostiikat sekä pysähtyy `INPUTS_CHANGED`-virheeseen, jos tarkistusinputit vaihtuvat kesken ajon.
- Hallittu timeout tai peruutus päättää koko työkalun prosessipuun ja palauttaa `ERROR/2`:n. OWASP Dependency-Checkille varataan 2700 sekuntia ja vain erikseen hyväksytylle DeepSec-ajolle 7200 sekuntia. `security-code.txt` on nykyajon redaktoitu yhteenveto, ei vanhan ajon jäämä.
- Tallenna manifestiin analysoijan tarkka nimi, versio, komento ja scope. CLI-versiot tulevat työkalulukosta, Gradle-versio wrapperista ja analyysipluginien versiot version catalogista.
- Validoi jokaisen projektin `config/check-exceptions.json` ennen tarkistusta. Poikkeuksella on oltava yksilöllinen tunniste, tarkka rajaus, perustelu, omistaja, seurantatunniste ja voimassa oleva päättymispäivä; estetty tai liian laaja poikkeus pysäyttää ajon tilaan `ERROR/2`.
- Päivitä `AGENTS.md` ja `memory/MEMORY.md` jokaisessa projektissa, koska tarkistusvastuut ja kehitystyön komentovirta muuttuvat.

**Projektikohtaiset erot**

- `KnitTools`: `lc` käyttää oikeaa Gradle ktlint-pluginia; `ac` käyttää `config/semgrep/knittools-security.yml` ja DeepSec `project-id=knittools`.
- `dBcheck`: `lc` lukee erillisen Detekt KtLint-wrapperin Checkstyle-raportin manifestin `ktlintReportFormat = detekt-checkstyle` -sopimuksella; `ac` käyttää `config/semgrep/dbcheck-security.yml` ja DeepSec `project-id=dbcheck`.

**Testisuunnitelma**

- PowerShell: `Get-Command ac` palauttaa `Function`, ei `Alias`; `Add-Content` toimii täydellä nimellä.
- Jokaisessa projektissa: `os.ps1 -ResolveOnly` palauttaa sen projektijuuren, johon wrapper kuuluu, riippumatta kutsujan nykyhakemistosta. Muiden komentojen projektijuurisopimus tarkistetaan niiden omien wrapperien mukaisesti.
- Kuiva tarkistus: jokainen komento tukee `-List` tai `-PlanOnly`, joka näyttää ajettavat työkalut ilman skannausta.
- Kevyt ajo: `lc`, `os`, `ss` ja `ms` tuottavat omat raporttitiedostot `reports/`-kansioon tai selkeän skip-rivin puuttuvasta työkalusta.
- Yhdistetty ajo: `sc -Full` ajaa dependency-, secret- ja Android-security-polut järjestyksessä ja lopuksi kirjoittaa yhteenvedon `reports/security-summary.txt`.

**Oletukset**

`reports/` pysyy gitignoressa. Lukitut binaarityokalut voidaan asentaa vain erillisella asennuskomennolla yhteiseen `.tools/`-hakemistoon. `ac` saa korvata PowerShellin `Add-Content`-aliaksen, koska se oli käyttäjän toivoma Android security -komento.
