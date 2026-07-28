# Android-check memory

## 2026-07-28: keskitetty tarkistusarkkitehtuuri

- Projektireititys on keskitetty tiedostoon `tools/ProjectCheckRouting.psm1`.
- Android-projektin tarkistusalueen lähdetotuus on projektin `config/android-check.json`, ei checkout-hakemiston nimi.
- Prosessien hallinta, semanttiset tulokset ja atominen raporttijulkaisu ovat tiedostossa `tools/CheckRuntime.psm1`.
- Projektikohtainen ajolukko on `.gradle/android-check-runtime/run.lock`; lukkoa ei saa sijoittaa `reports/`-puuhun, koska skannerien Gradle-tehtavat voivat seurata koko raporttihakemistoa outputtina.
- Ulkoisten työkalujen versiot on lukittu tiedostoon `config/tools.lock.json`; normaalit tarkistusajot eivät käytä latest-resoluutiota eivätkä asenna työkaluja. `tools/Install-AndroidCheckTools.ps1` on oletuksena PlanOnly ja hyväksyy myös eksplisiittisen `-PlanOnly`-valinnan.
- OWASP Dependency-Check voi kirjoittaa JSON/HTML-tulokset suoraan projektin `reports/`-hakemistoon. Wrapper poistaa vanhat yhteensopivuustiedostot ennen ajoa, kopioi nykyajon valmistuneet raportit stagingiin ja kieltaytyy parsimasta vanhaa JSON:ää epäonnistuneen ajon jälkeen.
- DeepSec on aina erillinen, nimenomaisen ulkoisen AI-palvelun luvan vaativa komento.
- CodeQL tarkistaa oletuksena GitHubin oletushaaran uusimman commitin; paikallisen HEAD-commitin tarkistus vaatii `-CurrentCommit`-valinnan.
- Projektikohtainen `config/check-exceptions.json` on pakollinen, ja estetty, vanhentunut tai liian laaja poikkeus pysayttaa tarkistuksen tekniseen virheeseen.
- `gradle/osv-scanner.toml`-tiedoston `[[IgnoredVulns]]`-poikkeus hyväksytään vain, kun sillä on yksilöllinen `id`, ei-tyhjä `reason` ja voimassa oleva `ignoreUntil` muodossa `yyyy-MM-dd`; muuten OSV-vaihe palauttaa `ERROR/2`.
- OSV 2.4.0 tulostaa `IgnoredVulns`-suodatukset advisory-tunnisteella eikä `Package`-etuliitteellä; wrapper tunnistaa sekä yksikön `has`- että aliaksia sisältävän monikon `have been filtered out because` -muodot ja raportoi suodatettujen löydösten todellisen määrän.
