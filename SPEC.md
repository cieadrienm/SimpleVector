# SPEC — Optimiseur PDF chirurgical pour SimpleVector

## 1. Objectif

Doter **SimpleVector** d’un moteur natif d’optimisation et de réduction de poids de fichiers PDF (sans aucune dépendance externe, 100 % Swift + `CoreGraphics` / `ImageIO` / `Accelerate` (`vImage`) / `zlib`), nettement supérieur au filtre Quartz d’Aperçu :
- **Zéro altération des vecteurs, textes, polices, liens, signets et annotations** grâce à une chirurgie directe au niveau du graphe d’objets PDF.
- **Passe structurelle sans perte** (nettoyage `/PieceInfo`, ramasse-miettes, déduplication SHA-256, recompression `zlib` niveau 9, Object Streams `/ObjStm` + `/XRef`).
- **Analyse intelligente de chaque image** : calcul du DPI effectif réel sur la page (`CGPDFScanner` + `CTM`), classification automatique du contenu (Photo, Graphique/Capture/Schéma, Scan texte/Plan N&B, Faux RGB/CMYK gris, Masque Alpha `/SMask`) et stratégie d’encodage optimale par catégorie.
- **Solveur de taille cible** (Rate-Distortion par multiplicateur de Lagrange sur SSIM pondéré par la surface visuelle sur page) pour atteindre un poids cible (ex. `2 Mo`, `5 Mo`, `10 Mo` ou libre) avec la dégradation visuelle minimale possible.
- **Interface studio** (audit visuel de répartition du poids, 4 modes dont *Taille cible*, tableau détaillé par image, comparateur Avant/Après), **CLI `--optimize`**, **HTTP `/v1/optimize`** et **MCP `simplevector_optimize`**.

## 2. Décisions verrouillées

1. **Traitement par lot** : document ouvert dans l’UI + `--optimize` en CLI pour les lots en V1.
2. **CMYK → sRGB** : conserver le CMYK en *Sans perte* et *Équilibré* ; convertir en sRGB en *Mail & Web* et *Taille cible* (surchargeable en mode expert).
3. **Recadrage de masque (*clip-crop*)** : option experte désactivée par défaut en V1 pour garantir la sécurité géométrique sur les masques complexes.

## 3. Fichiers créés et modifiés

### Nouveaux fichiers (`SimpleVectorCore/PDFOptimizer/`)
- `Sources/SimpleVectorCore/PDFOptimizer/PDFOptimizerTypes.swift` — Options, presets (`lossless`, `balanced`, `web`, `targetSize`, `custom`), types d’audit (`PDFSizeBreakdown`, `PDFImageReport`, `PDFOptimizationReport`, `PDFImageClass`).
- `Sources/SimpleVectorCore/PDFOptimizer/PDFObjectGraph.swift` — Parseur et sérialiseur PDF natif complet : lexing, valeurs PDF (`null`, `bool`, `int`, `real`, `name`, `string`, `hexString`, `array`, `dictionary`, `stream`, `ref`), lecture `xref` classique + `/XRef` streams + `/ObjStm` (PDF 1.5+), réécriture propre avec renumérotation, compression `zlib` niveau 9 (`deflateInit2`) et empaquetage `/ObjStm` + `/XRef`.
- `Sources/SimpleVectorCore/PDFOptimizer/PDFStructuralOptimizer.swift` — Audit initial, suppression `/PieceInfo` / `/Thumb` / métadonnées optionnelles, ramasse-miettes depuis `/Root` + `/Info`, déduplication SHA-256 des flux (images, ICC, polices, Form XObjects), recompression `FlateDecode` niveau 9.
- `Sources/SimpleVectorCore/PDFOptimizer/PDFImageAnalyzer.swift` — Parcours `CGPDFScanner` + pile `CTM` (pages + Form XObjects) pour calculer le DPI effectif réel et l’aire visuelle de chaque image ; décodage `CGImage` + analyse `vImage` (palette/entropie/gradients/chroma/bimodalité/alpha) + calcul SSIM rapide.
- `Sources/SimpleVectorCore/PDFOptimizer/PDFImageOptimizer.swift` — Recompression adaptative par classe (JPEG 4:2:0 / 4:4:4 / JPX, Flate palette indexée 4/8 bits + `/Predictor 15`, DeviceGray 8 bits, 1-bit monochrome, traitement séparé `/SMask`, conversion ICC CMYK → sRGB, rééchantillonnage `vImage` Lanczos, recadrage *clip-crop* optionnel).
- `Sources/SimpleVectorCore/PDFOptimizer/PDFTargetSizeSolver.swift` — Solveur Rate-Distortion parallèle par multiplicateur de Lagrange + point d’entrée principal `PDFOptimizer.analyze(data:)` et `PDFOptimizer.optimize(data:options:)`.

### Nouveaux fichiers UI (`SimpleVector/Views/`)
- `Sources/SimpleVector/Views/OptimizePDFSheet.swift` — Feuille modale complète (audit empilé avant/après, presets + taille cible, mode expert repliable, tableau des images, aperçu comparateur rideau Avant/Après, bouton enregistrer).

### Fichiers modifiés
- `Sources/SimpleVector/AppModel.swift` — État `showOptimizePDFSheet`, action `sourcePDFDataForOptimization()` et sauvegarde du PDF optimisé.
- `Sources/SimpleVector/Views/ContentView.swift` — Présentation de `.sheet(isPresented: $model.showOptimizePDFSheet)`.
- `Sources/SimpleVector/Views/TopBarAndStatusBar.swift` — Bouton `Alléger le PDF (⌥⌘E)` dans `TopBar`.
- `Sources/SimpleVector/Views/SheetsAndManual.swift` — Raccourci vers `Alléger / Optimiser le PDF…` dans `ExportSheet` + entrée dans `ShortcutsSheet` et `HelpManualSheet`.
- `Sources/SimpleVector/SimpleVectorApp.swift` — Commande menu `Fichier > Alléger / Optimiser le PDF… (⌥⌘E)` + parsing CLI `--optimize`.
- `Sources/SimpleVector/HeadlessCLI.swift` — `runOptimizeAndExit(arguments:)` (`--optimize <in> --output <out> [--preset ...] [--target-size ...] [--report json]`).
- `Sources/SimpleVector/Snapshot.swift` — Support `--view optimize` pour vérification visuelle hors écran.
- `Sources/SimpleVector/SelfTest.swift` — Auto-test de bout en bout de l’optimiseur (passe sans perte + adaptatif + taille cible).
- `Sources/SimpleVector/VectorController.swift` — Route HTTP `POST /v1/optimize`.
- `Sources/SimpleVectorMCPCore/Tools.swift` & `Proxy.swift` — Outil MCP `simplevector_optimize`.
- `Tests/SimpleVectorCoreTests/SimpleVectorCoreTests.swift` — Suite de tests dédiée (graphe PDF, déduplication, PieceInfo, CTM/DPI, classification photo/graphique/N&B/alpha, SSIM, solveur taille cible, validité `CGPDFDocument` + rendu intact).
- `DECISIONS.md`, `README.md`, `CHANGELOG.md` — Mise à jour finale (D8).

## 4. Risques classés & mitigations

1. **[Élevé] PDF complexes en entrée (ObjStm, XRef streams, prédicteurs PNG sur XRef, filtres chaînés `/Filter [/ASCII85Decode /FlateDecode]`, inline images)** :
   - *Mitigation* : parseur PDF robuste gérant `xref` table, `xref` stream avec `/W` et `/Predictor 12` (PNG Up), `/ObjStm` décompressés, et repli sûr (si un objet image ou un filtre exotique `/JBIG2Decode`/`/CCITTFaxDecode` n’est pas décodable sans risque, conserver le flux brut intact).
2. **[Moyen] Corruption de transparence (`/SMask`, `/Mask`) ou de profils colorimétriques (`/ICCBased`, `/Indexed`, `/Separation`)** :
   - *Mitigation* : ne jamais aplatir `/SMask` dans RGB ; traiter `/SMask` indépendamment ; ne jamais convertir `/Separation` ou `/DeviceN` (tons directs imprimeur) ; préserver le profil ICC lorsqu’on garde l’espace d’origine.
3. **[Moyen] Réduction contre-productive (un flux recompressé plus lourd que l’original)** :
   - *Mitigation* : invariant strict — un flux (image ou contenu) n’est remplacé que si `newBytes.count < originalBytes.count` (sauf conversion explicite demandée ou si la somme globale baisse).
4. **[Faible] Performances sur gros PDF (50+ photos)** :
   - *Mitigation* : décodage et évaluation des candidats parallélisés via `DispatchQueue.concurrentPerform`, calcul SSIM sur miniature max 512 px si image > 512 px, et progression asynchrone sans bloquer le thread principal UI.

## 5. Plan de test

- `swift test` : tests unitaires et d’intégration couvrant :
  - Round-trip parseur/sérialiseur PDF (standard + `/ObjStm` + `/XRef`),
  - Suppression `/PieceInfo` + déduplication SHA-256 d’images et ICC,
  - Mesure exacte du DPI effectif via `CTM` (image 2000×2000 affichée en 1×1 pouce → 2000 DPI → rééchantillonnée proprement),
  - Classification automatique (photo bruit/dégradé → JPEG ; schéma 8 couleurs → Flate indexé sans perte ; scan texte N&B → Gray/1-bit ; faux RGB gris → DeviceGray ; alpha opaque supprimé),
  - Solveur de taille cible (atteint la cible sans la dépasser, préserve le SSIM élevé, gère proprement une cible impossible),
  - Validation `PDFDocument(data:)` et intégrité des textes/pages après optimisation.
- `.build/debug/SimpleVector --self-test`
- `.build/debug/SimpleVector --optimize ...` en CLI
- `.build/debug/SimpleVector --snapshot /tmp/simplevector-optimize.png --view optimize` + inspection visuelle.

## 6. Hors périmètre V1

- Aucune dépendance externe (Ghostscript, `qpdf`, `MuPDF`).
- Pas de modification de PDF chiffrés (`/Encrypt`).
- Pas de re-subsetting binaire des tables TrueType/CFF (uniquement déduplication des flux `/FontFile*`).
