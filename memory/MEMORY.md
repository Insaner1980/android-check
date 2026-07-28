# Android-check memory

## 2026-07-28: keskitetty tarkistusarkkitehtuuri

- Projektireititys on keskitetty tiedostoon `tools/ProjectCheckRouting.psm1`.
- Android-projektin tarkistusalueen lähdetotuus on projektin `config/android-check.json`, ei checkout-hakemiston nimi.
- Prosessien hallinta, semanttiset tulokset ja atominen raporttijulkaisu ovat tiedostossa `tools/CheckRuntime.psm1`.
- Ulkoisten työkalujen versiot on lukittu tiedostoon `config/tools.lock.json`; normaalit tarkistusajot eivät käytä latest-resoluutiota eivätkä asenna työkaluja.
- DeepSec on aina erillinen, nimenomaisen ulkoisen AI-palvelun luvan vaativa komento.
- CodeQL tarkistaa oletuksena GitHubin oletushaaran uusimman commitin; paikallisen HEAD-commitin tarkistus vaatii `-CurrentCommit`-valinnan.
- Projektikohtainen `config/check-exceptions.json` on pakollinen, ja estetty, vanhentunut tai liian laaja poikkeus pysayttaa tarkistuksen tekniseen virheeseen.
