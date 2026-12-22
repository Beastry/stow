# WAR fixtures (Tests/LZ4Tests.swift, "WAR and ITZ files")

OpenJDK 11's `jar` built `Plain.war` from a page, a `WEB-INF/web.xml`, a properties file and
`WEB-INF/lib/dependency.jar`, itself a JAR holding `dep.txt`. `jarsigner -digestalg SHA-256` built
`Signed.war` from it with a self-signed RSA test key whose alias was `stowfixture`. The key was deleted;
only the public certificate and signature are included, and `jarsigner -verify Signed.war` verifies them.
