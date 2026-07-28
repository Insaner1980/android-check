# Projektikohtaiset Android-tarkistuskomennot

**Yhteenveto**

Rakennetaan aktiivisille Android-projekteille sama komentomalli: `lc` hoitaa normaalin lint-laadun, `ac` Android-turvatarkistukset, `dc` dependency/supply-chain-tarkistukset, `ss` secret-scanit ja `sc` yhdistetyn security-ajon. Komennot toimivat projektikohtaisesti nykyisestä hakemistosta, koska PowerShell-profiilin resolveri etsii `tools\<komento>.ps1`-skriptejä ylöspäin hakemistopuusta.

`ac` on nyt PowerShellin oletusalias `Add-Content`:lle. Suunnitelmassa se korvataan käyttäjän pyynnön mukaisesti projektikomennolla; `Add-Content` jää käytettäväksi täydellä nimellä.

**Komennot**

| Komento | Pitkä nimi | Sisältö |
|---|---|---|
| `lc` | `lint-check` | `ktlintCheck`, `:app:detekt`, Android Lint, raportit `reports/ktlint.txt`, `reports/detekt.txt`, `reports/lint.txt`. |
| `ac` | `android-check` | Android-spesifi security: projektin Semgrep Android-säännöt ja `mobsfscan`. DeepSec ei kuulu koontiajoon. |
| `dc` | `dependency-check` | Gradle dependency verification, OSV-Scanner, OWASP Dependency-Check. |
| `ss` | `secret-scan` | Gitleaks + TruffleHog + tarvittaessa Semgrep secrets. |
| `ds` | `deep-sec` | Pelkkä DeepSec: `scan`, `report:custom`, `report`, `revalidate`. |
| `ms` | `mobsf-scan` | Pelkkä MobSF/mobsfscan Android static scan. |
| `os` | `osv-scan` | Pelkkä OSV-Scanner; projektin paikalliset `.worktrees`, `.deepsec` ja `caches` rajataan pois. |
| `ql` | `codeql-check` | GitHub CodeQL -workflow/status GitHub CLI:n kautta. Oletus tarkistaa GitHubin oletushaaran uusimman commitin; `-CurrentCommit` tarkistaa paikallisen HEAD-commitin ja hylkää likaisen työpuun. |
| `db` | `dependabot-check` | Tarkistaa/lisää Dependabot-konfiguraation ja näyttää Dependabot-alertit GitHub CLI:llä. |
| `pc` | `pmd-check` | PMD CPD duplicate scan Kotlin/Java-lähteille, raportti `reports/pmd-cpd.txt`. |
| `cs` | `compose-stability` | Skydoves Compose Stability Analyzer `:app:stabilityCheck`, raportti `reports/compose-stability.txt`, kun Gradle-plugin on projektissa käytössä. |
| `cr` | `compose-rules` | mrmans0n compose-rules ktlint/detekt-polkujen kautta, raportit `reports/compose-rules-ktlint.txt` ja `reports/compose-rules-detekt.txt`. |
| `ga` | `google-android-security` | Google Android Security Lints Android Lintin kautta, raportti `reports/google-android-security.txt`. |
| `sc` | `security-check` | Yhdistetty ajo: `dc`, `ss` ja kevyt Semgrep; `-Full` lisää `ac`:n, mutta ei DeepSecia. |

**Toteutusmuutokset**

- Lisää keskitetty helper-moduuli `C:\Dev\Android-check\tools\AndroidProjectChecks.psm1`, jossa on yhteinen raportointi, työkalun löytymisen tarkistus, Gradle-wrapperin käyttö, `reports/`-polut ja projektin tunnistus.
- Lisää jokaiseen projektiin ohuet kaksikirjaimiset wrapperit `tools/lc.ps1`, `tools/ac.ps1`, `tools/dc.ps1`, `tools/ss.ps1`, `tools/ds.ps1`, `tools/ms.ps1`, `tools/os.ps1`, `tools/ql.ps1`, `tools/db.ps1`, `tools/pc.ps1`, `tools/cs.ps1`, `tools/cr.ps1`, `tools/ga.ps1` ja `tools/sc.ps1`, jotka kutsuvat samaa keskitettyä moduulia.
- Päivitä PowerShell-profiiliin funktiot `ac`, `dc`, `ss`, `ds`, `ms`, `os`, `ql`, `db`, `pc`, `cs`, `cr`, `ga` sekä pitkät nimet. Profiili poistaa `Alias:ac`-aliaksen ennen `ac`-funktion luontia.
- Tee `lc`:stä aidosti projektikohtainen lisäämällä jokaiselle aktiiviselle projektille oma `tools/lc.ps1`, jotta komento ei enää putoa fallbackiin.
- Lukitse ulkoiset tyokalut tiedostoon `config/tools.lock.json`. Tavallinen tarkistusajo ei lataa tai asenna tyokaluja, vaan puuttuva tai vaaranversion tyokalu tuottaa teknisen virheen. Erillinen `tools/Install-AndroidCheckTools.ps1` näyttää oletuksena vain asennussuunnitelman.
- Validoi jokaisen projektin `config/check-exceptions.json` ennen tarkistusta. Poikkeuksella on oltava yksilöllinen tunniste, tarkka rajaus, perustelu, omistaja, seurantatunniste ja voimassa oleva päättymispäivä; estetty tai liian laaja poikkeus pysäyttää ajon tilaan `ERROR/2`.
- Päivitä `AGENTS.md` ja `memory/MEMORY.md` jokaisessa projektissa, koska tarkistusvastuut ja kehitystyön komentovirta muuttuvat.

**Projektikohtaiset erot**

- `KnitTools`: `lc` käyttää oikeaa Gradle ktlint-pluginia; `ac` käyttää `config/semgrep/knittools-security.yml` ja DeepSec `project-id=knittools`.
- `dBcheck`: `lc` huomioi, että `ktlintCheck` on alias `detekt`-ajolle; `ac` käyttää `config/semgrep/dbcheck-security.yml` ja DeepSec `project-id=dbcheck`.

**Testisuunnitelma**

- PowerShell: `Get-Command ac` palauttaa `Function`, ei `Alias`; `Add-Content` toimii täydellä nimellä.
- Jokaisessa projektissa: `lc -ResolveOnly`, `ac -ResolveOnly`, `dc -ResolveOnly`, `ss -ResolveOnly` palauttavat saman projektijuuren, jossa komento ajettiin.
- Kuiva tarkistus: jokainen komento tukee `-List` tai `-PlanOnly`, joka näyttää ajettavat työkalut ilman skannausta.
- Kevyt ajo: `lc`, `os`, `ss` ja `ms` tuottavat omat raporttitiedostot `reports/`-kansioon tai selkeän skip-rivin puuttuvasta työkalusta.
- Yhdistetty ajo: `sc -Full` ajaa dependency-, secret- ja Android-security-polut järjestyksessä ja lopuksi kirjoittaa yhteenvedon `reports/security-summary.txt`.

**Oletukset**

`reports/` pysyy gitignoressa. Lukitut binaarityokalut voidaan asentaa vain erillisella asennuskomennolla yhteiseen `.tools/`-hakemistoon. `ac` saa korvata PowerShellin `Add-Content`-aliaksen, koska se oli käyttäjän toivoma Android security -komento.
