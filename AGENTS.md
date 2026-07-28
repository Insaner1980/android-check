<claude-mem-context>
# Memory Context

# [Android-check] recent context, 2026-05-16 11:33am GMT+3

No previous sessions found.
</claude-mem-context>

# Android-checkin arkkitehtuuri

- `tools/ProjectCheckRouting.psm1` tunnistaa Android- ja Windows-projektit rakenteesta ja reitittaa profiilikomennot oikeaan keskitettyyn toteutukseen.
- `tools/AndroidProjectChecks.psm1` lukee jokaisesta Android-projektista pakollisen `config/android-check.json`-manifestin. Projektin nimi, moduulit ja Gradle-tehtavat eivat saa perustua checkout-hakemiston nimeen.
- `tools/CheckRuntime.psm1` omistaa semanttiset tilat `CLEAN`, `FINDINGS`, `ERROR`, `NOT_APPLICABLE` ja `UNKNOWN`, prosessien timeoutit seka atomisen raporttijulkaisun.
- Tavallinen tarkistusajo ei asenna tai paivita tyokaluja. Versiot tulevat tiedostosta `config/tools.lock.json`; erillinen `tools/Install-AndroidCheckTools.ps1` on oletuksena muutoksia tekematon PlanOnly-ajo.
- Raportit kirjoitetaan ensin ajokohtaiseen staging-hakemistoon, julkaistaan `reports/runs/<runId>`-hakemistoon ja vasta sen jalkeen yhteensopivuuspolkuihin.
- Tekninen virhe on aina `ERROR` ja exit code 2. Exit code 1 on varattu luotettavasti valmistuneen tarkistuksen loydoksille.
- `codeql-check` tarkistaa oletuksena GitHubin oletushaaran uusimman commitin. `-CurrentCommit` rajaa tarkistuksen paikalliseen HEAD-committiin ja likainen tyopuu tuottaa `ERROR/2`.
- Projektikohtaiset poikkeukset ovat tiedostossa `config/check-exceptions.json`; ne validoidaan ennen ajoa ja niiden on oltava tarkasti rajattuja, omistettuja, seurattuja ja maarajassa voimassa.
- DeepSec ei kuulu `ac`- tai `sc -Full` -ajoihin. `ds` vaatii eksplisiittiset `-AllowExternalAI`- ja `-Provider`-parametrit.
