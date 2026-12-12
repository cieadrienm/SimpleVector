# DECISIONS — SimpleVector

Journal des choix structurants : contexte, décision, ce qui a été écarté. Toutes les décisions initiales ont été prises le 26 octobre 2026 à partir de la demande d'Adrien (« SimpleVector serait une application des SimpleApps permettant d'ouvrir les svg et pdf et de les éditer et de les sauver. On peut éditer le texte des pdf qui ont du texte, signer, rajouter des éléments, en mode multipage aussi. Tout est très optimisé, simple fluide rapide et élégant. »).

---

## Modèle vectoriel, PDF éditable et SVG multipage

- **D1 — Modèle de document multipage unifié (`VectorDocument`) hybride PDF + SVG.**
  - **Contexte** : L'application doit ouvrir aussi bien un plan de feu `.svg` qu'un contrat ou une fiche technique `.pdf` multipage, permettre d'éditer les textes, de signer, d'ajouter des éléments ou des pages et d'exporter le résultat en `.pdf`, `.svg` ou `.png`.
  - **Décision** : `VectorDocument` contient une liste ordonnée de `VectorPage`. Chaque page possède ses dimensions en points (`595×842 pt` A4 portrait, `842×595 pt` A4 paysage, etc.), un flux PDF vectoriel optionnel par page (`pdfPageData: Data?`) et une pile d'éléments vectoriels typés (`VectorElementKind` : `.text`, `.path`, `.shape`, `.signature`, `.stamp`) en coordonnées page haut-gauche (`0…width`, `0…height`).
  - **Écarté** : Deux modèles séparés (un mode PDF non vectoriel type Aperçu et un mode SVG séparé) qui empêcheraient de combiner pages PDF et pages SVG ou de convertir un PDF annoté en SVG multipage.

- **D2 — Édition directe du texte intégré aux PDF par extraction des polices embarquées (`PDFEmbeddedFontRegistry`), `PDFSelection`, segmentation verticale par bandes d'encre `2x` (`PDFPageBitmapAnalyzer`) et masquage vectoriel à la demande (`activeMaskRects`).**
  - **Contexte** : Les PDF embarquent leurs polices dans des flux binaires `/FontFile2` / `/FontFile3` souvent sous-ensemblés (*subset fonts* préfixées `ABCDEF+`, comme `CAAAAA+Poppins-Medium` ou `AAAAAA+LEMONMILK-Bold`). Comme PDFKit n'enregistre pas ces polices dans `CTFontManager`, `PDFSelection.attributedString` retombait sur `Helvetica`. De plus, dans les PDF Canva/Illustrator dont la `FontBBox` est surdimensionnée (`27,7 pt` pour un titre de `16,9 pt`), `PDFSelection.bounds` déborde sur la ligne de texte suivante.
  - **Décision** : Avant d'interroger `PDFSelection`, `PDFEmbeddedFontRegistry.shared.registerFonts(fromPDFData:)` extrait tous les flux `/FontFile2`, `/FontFile3` et `/FontFile` du `CGPDFDocument`, retire les préfixes `ABCDEF+` dans la table TrueType `name`, complète la table `cmap` à partir du flux `/ToUnicode`, complète automatiquement les sous-jeux de polices ouvertes (`Poppins`, `DM Serif Display`, etc.) dans `~/Library/Application Support/SimpleVector/Fonts/` et les enregistre via `CTFontManagerRegisterFontsForURL`. Pour les sous-jeux propriétaires hors-ligne (`LEMONMILK-Bold`), `adaptStringForSubsetFont` utilise le glyphe de base embarqué (`E`) et synthétise vectoriellement tout accent manquant (`É`). Côté géométrie, `PDFPageBitmapAnalyzer` segmente verticalement les bandes d'encre `2x` (`rowInkCount` + *valley splitting*) pour isoler strictement la ligne visée (`tightInkRect`, `maskColorHex`, `baselineY`, `selX`).
  - **Écarté** : Substitution systématique par `Helvetica` lorsque la police du PDF n'est pas installée dans `/Library/Fonts` ; utilisation directe de `PDFSelection.bounds` pour le masque ; masque `#FFFFFF` fixe.

- **D3 — Signatures et tampons hybrides : tracés calligraphiques vectoriels ET fichiers externes (`.pdf`, `.png`, `.jpg`, `.svg`…) avec détourage automatique du papier blanc (`AssetImageCodec`) et rotation libre.**
  - **Contexte** : Outre les signatures calligraphiques tracées au trackpad, les utilisateurs disposent souvent de signatures scannées/photographiées ou de tampons officiels en `.pdf`, `.png` ou `.jpg` (parfois sur fond papier blanc non détouré), et souhaitent pouvoir orienter librement le tampon sur la page.
  - **Décision** : Deux dossiers dédiés `~/Library/Application Support/SimpleVector/Signatures/` et `~/Library/Application Support/SimpleVector/Stamps/` stockent les fichiers `.pdf`, `.png`, `.jpg`, `.jpeg`, `.tiff`, `.heic`, `.webp` et `.svg`, accessibles à la fois depuis le Finder (bouton icône dossier) et via un bouton d'import `+ Fichier…` (`NSOpenPanel`). `AssetImageCodec` supprime automatiquement le fond papier blanc par analyse de luminance/saturation et recadre les marges blanches d'un scan A4 (désactivable par élément pour conserver le flux `CGPDFPage` 100 % vectoriel d'un PDF déjà transparent). Chaque élément dispose d'une poignée de rotation interactive sur le canevas (`⇧` par pas de `15°`) et d'un curseur `-180° … +180°` dans l'inspecteur.
  - **Écarté** : Forcer l'utilisateur à détourer et recadrer manuellement ses scans de signature/tampon dans un logiciel tiers avant import, ou limiter les tampons à une orientation fixe.

- **D4 — Rendu 60–120 Hz ProMotion avec cache de géométrie (`VectorSceneRenderCache`) et frustum culling (G42, G46).**
  - **Contexte** : Un document multipage contenant des dizaines de blocs PDF, de tracés SVG et de signatures doit défiler et zoomer jusqu'à `600 %` sans aucune allocation de `Path` ni de `PDFDocument` par frame.
  - **Décision** : `VectorSceneRenderCache` pré-construit une seule fois les `Path` SwiftUI en coordonnées page par `(page.id, document.revision)` et les images de fond PDF haute résolution par `(page.id, pdfData.count)`. Le canevas (`Canvas(rendersAsynchronously: true)`) élimine les éléments hors champ (`visiblePageRect`) et projette chaque chemin via une unique `CGAffineTransform` (`geom.pageToPaneTransform`). Les transitions de cadrage (`Z` Réinitialiser la vue, `⇧Z` / `F` Cadrer tout ou la sélection) sont interpolées en quartique ease-out au taux de rafraîchissement natif de l'écran (`NSScreen.maximumFramesPerSecond`, jusqu'à 120 Hz) et s'arrêtent immédiatement à convergence (0 % CPU au repos).
  - **Écarté** : Reconstruction de `PDFDocument(data:)` ou de `Path` dans la fermeture `Canvas` à chaque frame.

- **D5 — Sérialisation SVG multipage compatible Inkscape (`<inkscape:page>`) et import SVG 1.1/2.0 sans dépendance externe.**
  - **Contexte** : Le standard SVG 1.1 est historiquement monopage, mais les plans techniques et documents annotés dans SimpleVector peuvent comporter plusieurs pages.
  - **Décision** : `SVGCodec.exportSVG` génère un SVG standard pour une page unique, et pour un document multipage utilise des groupes `<g id="page-N" inkscape:groupmode="layer" data-page-width="..." data-page-height="...">` accompagnés des déclarations `<inkscape:page>` dans `<sodipodi:namedview>`, ce qui permet une ré-ouverture fidèle page par page dans SimpleVector tout en restant lisible dans Inkscape et les navigateurs web.
  - **Écarté** : Dépendance à `librsvg` ou `cairo` (contraire à G9 / zéro dépendance externe).

- **D6 — Ports de la famille Simple (`x = 6`, G92) : HTTP `/v1` sur `127.0.0.1:17960`, OSC entrée `0.0.0.0:9160`, retour OSC `127.0.0.1:9161`.**
  - **Contexte** : SimpleVector s'intègre à l'écosystème de régie de la cie Adrien M (API HTTP JSON `/v1`, serveur MCP `simplevector-mcp` embarqué dans `Contents/MacOS/` et pilotage OSC).
  - **Décision** : Attribution du créneau `x = 6` dans `SimpleFamily/GUIDELINES.md` (G92).

- **D7 — Démarrage sur page A4 vierge sans fichier démo et menu `Fichier > Ouvrir récent` (`0.1.2`).**
  - **Contexte** : Préférence explicite d'Adrien de ne pas pré-charger ni proposer de fichier de démonstration dans l'interface, et de disposer du sous-menu standard `Fichier > Ouvrir récent`.
  - **Décision** : `VectorController` s'initialise sur une page A4 Portrait vierge (`Sans titre`), toutes les entrées UI de démo sont retirées (`SyntheticDocument` est conservé uniquement pour `--self-test`), et `AppModel` maintient `recentURLs` (jusqu'à 12 fichiers existants, synchronisés avec `NSDocumentController.shared` et persistés dans `UserDefaults`).
  - **Écarté** : Pré-chargement d'un contrat PDF + plan SVG de démonstration au démarrage.

- **D8 — Optimiseur PDF chirurgical natif sans dépendance (`PDFOptimizer`) avec analyse sémantique d'images et solveur de taille cible perceptuel (`SSIM` / Lagrange).**
  - **Contexte** : Le filtre Quartz « Réduire la taille du fichier » d'Aperçu compresse aveuglément toutes les images en JPEG basse qualité, abîme les schémas/captures et les masques alpha, ignore le DPI effectif d'affichage et conserve les données privées Illustrator/Photoshop (`/PieceInfo`) ainsi que les flux dupliqués.
  - **Décision** : Implémentation d'un parseur/sérialiseur de graphe d'objets PDF pur Swift (`PDFObjectGraph`, support `xref` + `/XRef` + `/ObjStm` + `zlib` niveau 9 + prédicteurs PNG), d'une passe structurelle sans perte (`PDFStructuralOptimizer` : retrait `/PieceInfo`/`/Thumb`, GC, déduplication SHA-256), d'un analyseur `CTM`/DPI + classifieur d'images `vImage` (`PDFImageAnalyzer` : photo, graphique/capture sans perte indexé 4/8 bits, scan N&B 1 bit/gris, faux RGB → DeviceGray, `/SMask` séparé) et d'un solveur de taille cible par frontière de Pareto + multiplicateur de Lagrange pondéré par l'aire visuelle et le score SSIM (`PDFTargetSizeSolver`). Conservation du CMYK en *Sans perte* / *Équilibré*, conversion sRGB en *Mail & Web* / *Taille cible*.
  - **Écarté** : Dépendance externe à Ghostscript, `qpdf` ou `MuPDF` (contraire à G9 / zéro dépendance) ; rastérisation globale via `CGContext` qui détruirait les vecteurs, hyperliens et signets.

---

## Remis à plus tard

- Édition booléenne de chemins de Bézier (union, soustraction, intersection de formes).
- Signature cryptographique X.509 / PAdES par certificat matériel à puce (la signature vectorielle calligraphique et l'aplatissement PDF vectoriel couvrent tous les besoins de validation et de paraphage de la compagnie).

---

## Mesures

- **Binaire `SimpleVector` (release, arm64)** : **3,6 Mo** (contre > 1,5 Go pour Adobe Acrobat / Illustrator ou ~380 Mo pour Inkscape).
- **Binaire `simplevector-mcp` (release, arm64)** : **168 Ko**.
- **Bundle `SimpleVector.app` complet signé** : **4,3 Mo** (règle G41 : binaire < 5 Mo, `.app` < 10 Mo).
- **Exécution complète de la suite `swift test` (5 suites Core + App + MCP)** : **75 ms**.
- **Import d'un PDF multipage + extraction des lignes de texte éditables** : **< 18 ms**.
