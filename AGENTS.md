<claude-mem-context>
# Memory Context

# [Android-check] recent context, 2026-05-16 11:33am GMT+3

No previous sessions found.
</claude-mem-context>

# Android-checkin arkkitehtuuri

- `tools/ProjectCheckRouting.psm1` tunnistaa Android- ja Windows-projektit rakenteesta ja reitittaa profiilikomennot oikeaan keskitettyyn toteutukseen.
- `tools/AndroidProjectChecks.psm1` lukee jokaisesta Android-projektista pakollisen `config/android-check.json`-manifestin. Projektin nimi, moduulit ja Gradle-tehtavat eivat saa perustua checkout-hakemiston nimeen.
- `tools/CheckRuntime.psm1` omistaa semanttiset tilat `CLEAN`, `FINDINGS`, `ERROR`, `NOT_APPLICABLE` ja `UNKNOWN`, prosessien timeoutit seka atomisen raporttijulkaisun.
- Ajokohtainen yksinoikeuslukko sijaitsee projektin `.gradle/android-check-runtime/run.lock`-polussa, ei generoidussa `reports/`-puussa, jotta raportteja tuottavat Gradle-tehtavat voivat turvallisesti seurata output-hakemistoaan.
- Tavallinen tarkistusajo ei asenna tai paivita tyokaluja. Versiot tulevat tiedostosta `config/tools.lock.json`; erillinen `tools/Install-AndroidCheckTools.ps1` on oletuksena muutoksia tekematon PlanOnly-ajo ja tukee myos eksplisiittista `-PlanOnly`-valintaa.
- Raportit kirjoitetaan ensin ajokohtaiseen staging-hakemistoon, julkaistaan `reports/runs/<runId>`-hakemistoon ja vasta sen jalkeen yhteensopivuuspolkuihin.
- Jos ulkoinen Gradle-plugin kirjoittaa raportin suoraan projektin `reports/`-yhteensopivuuspolkuun, wrapper poistaa vanhan raportin ennen ajoa ja kopioi vain nykyajon valmistuneen raportin stagingiin ennen parsintaa ja julkaisua.
- Tekninen virhe on aina `ERROR` ja exit code 2. Exit code 1 on varattu luotettavasti valmistuneen tarkistuksen loydoksille.
- `codeql-check` tarkistaa oletuksena GitHubin oletushaaran uusimman commitin. `-CurrentCommit` rajaa tarkistuksen paikalliseen HEAD-committiin ja likainen tyopuu tuottaa `ERROR/2`.
- Projektikohtaiset poikkeukset ovat tiedostossa `config/check-exceptions.json`; ne validoidaan ennen ajoa ja niiden on oltava tarkasti rajattuja, omistettuja, seurattuja ja maarajassa voimassa.
- OSV:n advisory-kohtaiset `[[IgnoredVulns]]`-poikkeukset vaativat yksilöllisen tunnisteen, perustelun ja ISO-muotoisen `ignoreUntil`-määräajan; puuttuva, virheellinen tai vanhentunut määräaika pysäyttää ajon tekniseen virheeseen.
- OSV-yhteenveto laskee sekä pakettikohtaiset että advisory-kohtaiset `has/have been filtered out because` -rivit, jotta määräaikaisten poikkeusten käyttö näkyy raportissa eikä tuota väärää nollaa.
- DeepSec ei kuulu `ac`- tai `sc -Full` -ajoihin. `ds` vaatii eksplisiittiset `-AllowExternalAI`- ja `-Provider`-parametrit.
