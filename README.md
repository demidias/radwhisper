# RadWhisper

Dictée vocale médicale **100 % locale** pour macOS (Apple Silicon). C'est une application discrète de barre des menus, qui insère le texte dicté en français **au curseur de n'importe quelle application** : Word, navigateur, logiciel métier, Mail…

- Reconnaissance vocale : **WhisperKit** (`whisper-large-v3-turbo` en CoreML, sur le GPU et le Neural Engine), préchargée en mémoire.
- Post-traitement en deux niveaux :
  - niveau 1, déterministe : commandes vocales françaises, lexique, typographie ;
  - niveau 2, optionnel : petit LLM local avec garde-fous.
- Push-to-talk au clavier (Option droite par défaut) ou boutons d'un micro de dictée USB (SpeechMike, PowerMic).
- Modèles de compte rendu avec champs `[...]` navigables, historique en mémoire des 10 dernières dictées, HUD flottant.
- Aucune donnée vocale ni textuelle ne sort de la machine.

> État : MVP. Ce qui a été vérifié sur le runner Mac mini (M6, sans écran) :
> - le cœur (50 vérifications) ;
> - la compilation de l'application ;
> - une chaîne complète « audio → texte » : environ 0,9 s de transcription pour 10 s de parole, après chauffe.
>
> L'interface (raccourcis, collage, HUD, boutons HID) **reste à tester en usage réel** sur votre Mac.

---

## 1. Installation

### Option A — récupérer l'application construite par la CI (le plus simple)
1. Ouvrez Gitea ▸ `demidias/radwhisper` ▸ **Actions** ▸ dernier run vert ▸ artefact `RadWhisper-<sha>`.
2. Décompressez l'archive, puis retirez l'attribut de quarantaine (l'application n'est pas notariée) :
   ```bash
   xattr -dr com.apple.quarantine ~/Downloads/RadWhisper.app
   ```
3. Installez-la :
   ```bash
   mv ~/Downloads/RadWhisper.app /Applications/
   ```

### Option B — compiler sur votre Mac
Il suffit des **outils en ligne de commande** (`xcode-select --install`, Swift 5.10 ou plus récent) ; Xcode n'est pas nécessaire.
```bash
git clone https://gitea.diagstream.fr/demidias/radwhisper.git && cd radwhisper
```
```bash
./scripts/build-app.sh
```
```bash
cp -R dist/RadWhisper.app /Applications/ && open /Applications/RadWhisper.app
```

### Signature et autorisations (important)
macOS associe les autorisations (Accessibilité, Micro…) à la **signature** de l'application.

- **Signature « ad hoc »** (par défaut, et celle de la CI) : vous devrez ré-autoriser l'application après chaque nouvelle version.
- **Certificat local stable** : il évite ces ré-autorisations. Pour le créer, une seule fois :
  1. Ouvrez **Trousseaux d'accès** ▸ menu *Trousseaux d'accès* ▸ *Assistant de certification* ▸ **Créer un certificat…**
  2. Nom : `RadWhisper Dev`. Type d'identité : *Racine auto-signée*. Type de certificat : **Signature de code**.
  3. Construisez ensuite avec ce certificat :
     ```bash
     SIGN_IDENTITY="RadWhisper Dev" ./scripts/build-app.sh
     ```

## 2. Premier lancement
1. Lancez RadWhisper. Une icône d'onde apparaît dans la barre des menus ; il n'y a pas d'icône dans le Dock.
2. **Au tout premier lancement**, le modèle (environ 1,6 Go) est téléchargé dans `~/Library/Application Support/RadWhisper/models`, ce qui prend quelques minutes. Les lancements suivants n'accèdent plus au réseau : le modèle se charge en moins d'une seconde.
3. Accordez les autorisations demandées (aussi accessibles par le menu ▸ *Autorisations*) :

   | Autorisation | Utilité |
   |---|---|
   | **Micro** | Enregistrer la dictée |
   | **Accessibilité** | Raccourci global, `Cmd+V` simulé, lecture du texte avant le curseur, navigation entre champs |
   | **Surveillance de l'entrée** | Boutons HID d'un micro de dictée USB (uniquement si activés) |

   Après avoir accordé l'Accessibilité, **relancez** l'application.
4. Pour figer le mode hors ligne, passez `"hors_ligne": true` dans `config.json`.

## 3. Utilisation
| Action | Par défaut |
|---|---|
| Dicter (push-to-talk) | **maintenir Option droite**, parler, relâcher |
| Annuler pendant l'écoute | `Échap` |
| Champ `[...]` suivant / précédent | `Ctrl+Option+N` / `Ctrl+Option+P` |
| Re-coller la dernière dictée | `Ctrl+Option+V` |

Une combinaison avec Option droite (par exemple `Option+E` pour « ´ ») annule la dictée : vos raccourcis clavier habituels continuent de fonctionner.

Fonctionnement :
- Le texte est collé via le presse-papiers, qui est ensuite restauré. Le contenu temporaire est marqué « transitoire » pour que les gestionnaires de presse-papiers l'ignorent.
- Si vous changez d'application pendant la transcription, rien n'est collé : le texte reste dans **menu ▸ Historique**, où un clic le copie.
- L'espace initial et la majuscule s'adaptent au texte qui précède le curseur (« …normal, » + « La rate » → « …normal, la rate »).

### Dictée au fil de l'eau
**Menu ▸ Dictée au fil de l'eau** (ou `config.json ▸ dictee_continue.actif`) : le texte s'insère **à chaque pause**, pendant que vous continuez à parler, comme avec Dragon.

- Une pause de 0,7 s (`pause_ms`) termine une phrase : elle est reconnue puis collée au curseur, en général en moins d'une seconde.
- L'indicateur affiche les mots en cours de reconnaissance, puis « ✓ » et la dernière phrase insérée.
- À la fin de la dictée (relâcher la touche ou le bouton), seule la dernière phrase reste à reconnaître.
- Les commandes vocales, le lexique, les modèles (« insérer modèle… ») et l'adaptation au texte qui précède fonctionnent phrase par phrase.
- Dès que vous dictez la ponctuation (« virgule », « point »), RadWhisper retire aussi la ponctuation devinée par Whisper dans les phrases suivantes.
- `Échap` arrête la dictée ; les phrases déjà insérées restent (Cmd+Z dans l'application pour les retirer).
- La correction par l'IA externe ou le LLM local ne s'applique pas dans ce mode : utilisez « Corriger la sélection » après coup.
- Si une phrase est souvent coupée au milieu, augmentez `pause_ms` (900–1000) ; pour plus de réactivité, baissez-le (500).

### Commandes vocales
| Dites | Résultat |
|---|---|
| virgule · point · point final | `,` `.` |
| point-virgule · deux-points | `;` `:` (avec espace insécable) |
| point d'interrogation · point d'exclamation · points de suspension | `?` `!` `…` |
| à la ligne · nouvelle ligne | retour à la ligne |
| nouveau paragraphe | ligne vide |
| ouvrez / fermez la parenthèse | `(` `)` |
| ouvrez / fermez les guillemets | `« »` |
| tiret | `- ` en début de ligne (puce), ` – ` ailleurs |
| barre oblique | `/` |

« Point » seul n'est pas converti quand il s'agit du nom commun (« le point de ponction », « point culminant »).

Ponctuation automatique de Whisper (`ponctuation_whisper` = `"auto"`) :
- si vous dictez la ponctuation, celle que Whisper ajoute de lui-même est retirée ;
- sinon, elle est conservée.

Les hésitations (« euh », « hum ») sont supprimées.

### Modèles (macros)
Dites **« insérer modèle *nom* »**, par exemple « insérer modèle écho abdo normale ». Le modèle est collé, puis son premier champ `[...]` est sélectionné : dictez directement pour le remplir, puis passez au champ suivant avec `Ctrl+Option+N`.

- Les modèles sont des fichiers `~/Library/Application Support/RadWhisper/macros/<nom>.txt`.
- Une première ligne facultative `# alias: écho abdo, échographie abdominale` déclare d'autres noms. La reconnaissance tolère approximations, abréviations et accords.
- Ils sont aussi insérables depuis **menu ▸ Modèles**.

### Lexique (`lexique.json`)
- `vocabulaire` : termes spécialisés transmis à Whisper comme amorce, pour mieux les reconnaître. Les acronymes y gardent leur casse (`IRM`, `BI-RADS`).
- `remplacements` : corrections systématiques, par exemple `"bi rads": "BI-RADS"` ou `"hypo échogène": "hypoéchogène"`.
- `regex` : règles avancées, par exemple `"(\\d+) millimètres"` → `"$1 mm"`. **Sécurité** : une règle qui ferait disparaître ou modifierait un chiffre est ignorée.

### Orthographe médicale
RadWhisper corrige l'orthographe des termes médicaux que Whisper écrit presque juste, d'après un **dictionnaire de radiologie** de plus de 1 000 termes (anatomie, sémiologie, pathologie, technique) :
- accents et lettres doublées : « spondylolisthesis » → « spondylolisthésis », « hypoechogene » → « hypoéchogène », « adenopathies » → « adénopathies » ;
- ph/f, th/t, y/i, et une lettre de différence sur les mots longs (« pneumathose » → « pneumatose ») ;
- pluriels et féminins conservés.

Garde-fous : un mot connu du correcteur orthographique français de macOS n'est jamais modifié (« cote » reste « cote »), ni un mot qui ressemble à plusieurs termes, ni les acronymes en capitales.

Ajoutez vos propres termes dans **menu ▸ Orthographe médicale : dictionnaire personnel…** (`dictionnaire.txt`, un terme par ligne), puis **Recharger la configuration**. Le vocabulaire de `lexique.json` en fait aussi partie. Désactivation : `config.json ▸ postprocess.orthographe_medicale`.


### Homophones (et/est, a/à…)
Whisper confond des mots qui se prononcent pareil. RadWhisper choisit la bonne forme d'après les mots voisins : « Le foie **et** de taille normale » → « est », « nodule **a** contrôler » → « à », « le patient **à** bénéficié » → « a ».
- Paires corrigées : et/est, a/à, ou/où, son/sont, on/ont, ces/ses, ce/se, la/là, peu/peut, et -é/-er (« à contrôler »).
- Le correcteur apprend sur des phrases de radiologie fournies avec l'application (`Defaults/phrases-radiologie.txt`) **et sur vos comptes rendus et exemples validés de l'atelier** : plus votre corpus est riche, plus il est juste. Il se met à jour tout seul quand vous modifiez le corpus.
- Prudent : il ne corrige que lorsque le contexte est nettement en faveur de l'autre forme ; dans le doute, le mot reste tel quel.
- Local, instantané, aussi en dictée au fil de l'eau. **Menu ▸ Correction des homophones** pour l'activer ou le désactiver (comparez sur le banc d'essai), ou `"homophones": false` dans `config.json`.
### Profils par application
Dans `config.json`, la section `"profils"` adapte le traitement à l'application au premier plan, désignée par son identifiant de bundle :
```json
"profils": {
  "com.microsoft.Word": { "style": "compte_rendu", "llm_actif": true },
  "com.apple.mail":     { "style": "courrier" }
}
```
Pour connaître l'identifiant d'une application :
```bash
osascript -e 'id of app "Microsoft Word"'
```

## 4. Niveau 2 : LLM local (optionnel)
Le nettoyage par LLM (hésitations, répétitions, faux départs) passe par un serveur **local** compatible OpenAI. RadWhisper refuse toute adresse autre que `127.0.0.1` ou `localhost`.
```bash
python3 -m pip install mlx-lm
```
```bash
mlx_lm.server --model mlx-community/Qwen2.5-7B-Instruct-4bit --port 8080
```
Activez-le ensuite par **menu ▸ Mise en forme par LLM local**, ou avec `"actif": true` dans `[llm]`.

- **Garde-fous** : la sortie du LLM est rejetée, et le texte du niveau 1 conservé, si un chiffre, une négation (pas, sans, absence…) ou une latéralité (droite/gauche) change, ou si la longueur varie de façon suspecte.
- **Latence** : comptez 1 à 4 s de plus avec un modèle 7B. `Qwen2.5-3B-Instruct-4bit` est environ deux fois plus rapide.
- **Test sans dicter** :
  ```bash
  dist/radwhisper-cli llm "euh le foie est euh normal"
  ```

## 4 bis. Réduction du bruit
Avant la reconnaissance, l'audio est nettoyé (**menu ▸ Réduction du bruit**, ou `config.json` ▸ `audio`) :
- **passe-haut 100 Hz** (`passe_haut`) : ventilation, ronflement électrique, chocs sur le micro ;
- **réduction du bruit de fond** (`reduction_bruit`) : estimé sur les passages calmes de chaque dictée puis atténué. Choix : `doux` (conseillé, 12 dB au plus), `fort` (18 dB au plus, salle bruyante) ou `aucun`. Un débruitage plus agressif abîme la voix et fait plus d'erreurs de reconnaissance qu'il n'en évite ;
- **normalisation** (`normaliser`) : une voix faible ou éloignée est ramenée à un niveau régulier.
- **IA — DeepFilterNet** (`"reduction_bruit": "deepfilter"`) : réseau de neurones [DeepFilterNet 3](https://github.com/Rikorose/DeepFilterNet) (MIT/Apache), exécuté sur le Mac pendant la dictée, atténuation limitée à 18 dB. Plus efficace sur les bruits variables (voix lointaines, portes, machines), mais pas toujours meilleur pour la reconnaissance.

**Comparer sur vos enregistrements** : atelier ▸ Données ▸ **Comparer les réductions de bruit**. Vos 30 derniers exemples sont retranscrits avec chaque réglage, avec le taux d'erreurs de chacun ; **Utiliser** applique le meilleur. Les exemples sont conservés **bruts** (avant réduction du bruit), pour que la comparaison reste possible.

Un micro de dictée tenu près de la bouche (SpeechMike) reste la meilleure protection contre le bruit.

## 5. Micro de dictée USB (SpeechMike, PowerMic)
**Menu ▸ Configurer le micro de dictée (SpeechMike, PowerMic)…** : l'assistant
1. détecte le micro (Philips, Nuance, Olympus, ou choix dans la liste des périphériques USB) ;
2. demande l'autorisation **Surveillance de l'entrée**, sans laquelle macOS ne transmet pas les boutons (après l'avoir accordée, relancez RadWhisper) ;
3. demande d'appuyer sur le bouton voulu pour chaque action : dicter en maintenant (Record, ou curseur en position Lecture), démarrer/arrêter, champ suivant/précédent, annuler, recoller. **Passer** laisse une action sans bouton ;
4. propose d'utiliser aussi le micro du périphérique pour le son (sinon : **menu ▸ Micro**).

Le réglage est enregistré par l'app et prime sur la section `hid` de `config.json`. Relancer l'assistant permet de refaire ou de **désactiver** les boutons. Quittez Philips SpeechControl / SpeechExec s'ils sont ouverts : ils peuvent réserver le micro.

Réglage manuel (avancé) : **menu ▸ Micro de dictée : diagnostic ▸ Afficher les codes des boutons pressés**, puis dans `config.json` : `"hid": { "actif": true, "boutons": { "0xff00:0x3": "dicter", "0xff00:0x1=4": "champ_suivant" } }`. La forme `=valeur` concerne les micros qui codent plusieurs boutons dans un même élément.

Si votre micro est configuré en mode « clavier » (ses boutons envoient des touches F), utilisez plutôt ces touches dans `"raccourcis"`, par exemple `"dicter": "f13"`. `"exclusif": true` empêche les boutons d'envoyer en plus leurs touches au système.

## 6. Atelier d'entraînement : un Whisper adapté à votre voix
**Menu ▸ Atelier d'entraînement…**
1. **Comptes rendus** : collez ou importez (Word, RTF, texte) des comptes rendus *anonymisés* de scanner, échographie, IRM et radiographie.
2. **Lecture guidée** : lisez les passages proposés, comme vous dictez d'habitude (ponctuation dite comprise si c'est votre habitude). Chaque lecture validée devient un exemple.
   - **Lecture ciblée** (interrupteur en haut, ou bouton « Lecture ciblée… » sous la mesure du banc d'essai) : chaque mesure du banc relève les mots que le modèle rate (termes médicaux, côtés, chiffres, négations, mots longs). Seuls les passages qui les contiennent sont proposés, les plus utiles d'abord, avec les mots ciblés en orange. Les mots ratés absents du corpus sont signalés : ajoutez (ou générez avec l'IA) des comptes rendus qui les contiennent.
3. **Dictée et correction** : dictez librement, corrigez le texte, validez. L'exemple est enregistré et les corrections récurrentes sont proposées pour `lexique.json` (effet immédiat).
   - **Comptes rendus corrigés dans un autre logiciel** (Word, RIS…) : cochez **« Garder l'audio de mes dictées »** (onglet Dictée et correction ; 7 jours par défaut, 1 à 30). Dictez et corrigez vos comptes rendus comme d'habitude, où vous voulez. Ensuite, sélectionnez le compte rendu corrigé puis **menu ▸ Ajouter le compte rendu corrigé sélectionné à l'entraînement** (ou « Importer depuis le presse-papiers » / « Importer des fichiers… » dans l'atelier).
     - Chaque phrase dictée est retrouvée dans le texte corrigé (alignement mot à mot) : votre voix + le texte que vous avez validé = un exemple. Les longues dictées sont découpées aux pauses et retranscrites.
     - Vous vérifiez avant d'ajouter : un passage où un **côté, un chiffre ou une négation** a été changé est décoché par défaut (erreur de reconnaissance, ou changement d'avis ? réécoutez), de même qu'un passage très remanié. Le compte rendu peut aussi rejoindre le corpus (homophones, lecture ciblée, synthèse).
     - L'audio reste sur ce Mac (dossier `entrainement/dictees/`, exclu de Time Machine) et est effacé après le délai choisi, dès l'import, ou en décochant l'option.
4. **Entraînement** (≥ 30 exemples ; 30 à 60 min d'audio conseillées) : bouton **Entraîner**. Durée : 20 min à 1 h sur un M3, sur secteur de préférence.
   - Fine-tuning LoRA de `openai/whisper-large-v3-turbo` sur le GPU du Mac (PyTorch MPS).
   - Le modèle apprend sur le **même son qu'en dictée** : chaque exemple est nettoyé avec votre réglage de réduction du bruit (copie en cache dans `entrainement/audio-nettoye/`, l'original brut est conservé).
   - **Comme en dictée** : une fois sur deux, le modèle reçoit pendant l'entraînement la même amorce qu'en dictée (vocabulaire du lexique, phrase précédente du compte rendu) ; les mesures se font avec l'amorce de dictée.
   - **Meilleure passe** : à partir de 40 exemples d'entraînement, environ 12 % (5 à 30, jamais ceux du banc) servent de validation. Chaque passe est mesurée, la meilleure est gardée et l'entraînement s'arrête quand il ne progresse plus (le modèle n'apprend pas vos phrases par cœur).
   - **Variations du son** : à chaque passe, l'audio est rejoué un peu plus vite ou plus lentement (±10 %), plus ou moins fort, avec parfois un léger bruit ou un écho de pièce.
   - LoRA sur l'attention **et** les couches denses du décodeur (`fc1`, `fc2`, celles qui retiennent le vocabulaire) : la taille et la vitesse du modèle final ne changent pas. Les exemples sont traités deux par deux (gradients cumulés par 4) pour tenir dans la mémoire du Mac ; si la mémoire manque pendant une mesure, elle reprend exemple par exemple.
   - **Exemples de synthèse** (case à cocher au lancement) : vos comptes rendus du corpus (400 passages au plus, jamais ceux du banc, ceux qui contiennent des mots ratés d'abord) sont lus par les voix françaises du Mac (`say`, hors ligne ; dossier `entrainement/synthese/`). Ils n'entraînent que le **décodeur** : le vocabulaire et les tournures, pas la reconnaissance de la voix. Au plus autant d'exemples de synthèse que d'exemples réels. Installez une voix « améliorée » (Réglages Système ▸ Accessibilité ▸ Contenu énoncé ▸ Voix du système) pour une meilleure diction.
   - Mesure avant/après sur le **banc d'essai** (à défaut, sur ~10 % d'exemples tirés au hasard) : taux de mots erronés et **erreurs graves**.
   - Le modèle n'est installé que s'il fait moins d'erreurs **et pas plus d'erreurs graves** que le modèle actuel.
   - Conversion CoreML (whisperkittools) puis installation dans `models/perso-AAAAMMJJ-HHMM/`. Si la conversion échoue, **Relancer la conversion** la reprend sans réentraîner.
5. **Banc d'essai** (onglet Données) : **Créer le banc d'essai** réserve un quart des exemples (10 à 40), qui ne servent plus qu'à mesurer ; la colonne « Banc » permet d'en ajouter ou d'en retirer. **Mesurer le modèle actuel** retranscrit ces exemples avec la vraie chaîne de dictée (réduction du bruit, vocabulaire, post-traitement) et garde l'historique des mesures : changez de modèle (onglet Entraînement) puis mesurez à nouveau pour comparer. Chaque mesure met à jour la liste des **mots ratés** (`entrainement/mots-difficiles.json`) utilisée par la lecture ciblée.
   - **Boucle conseillée** : mesurer → lecture ciblée (et dictées corrigées) → entraîner → mesurer à nouveau.
   - **Choisir de nouveaux exemples réservés…** remplace le banc par un nouveau tirage (nombre réglable, 5 à 40) : de préférence parmi les exemples **enregistrés après le dernier entraînement**, qu'aucun modèle personnalisé n'a vus (mesure honnête), sinon parmi tous les exemples hors banc. Les anciens exemples du banc reviennent à l'entraînement ; les mesures précédentes restent dans l'historique, grisées (« ancien banc ») : mesurez à nouveau vos modèles pour les comparer.
   - **Erreurs graves** : côté (droit/gauche, bilatéral), chiffres et mesures, négations (« pas de », « sans », « absence »), termes de `lexique.json`, quand ils sont remplacés, omis ou ajoutés à tort. La liste détaillée est affichée sous la mesure.
   - Le modèle n'est installé **que s'il fait mieux** que le modèle actuel.
5. **Choix du modèle** : bouton « Utiliser ce modèle » ou **menu ▸ Modèle de reconnaissance**. Retour au modèle de base à tout moment. Si un modèle personnalisé ne se charge pas, RadWhisper revient seul au modèle de base.

Au premier entraînement, un environnement Python isolé (~4 Go : Python 3.11, PyTorch, transformers, coremltools) est installé dans `~/Library/Application Support/RadWhisper/outils-entrainement/`. Seuls ces logiciels et le modèle Whisper public sont téléchargés ; **les enregistrements ne quittent jamais le Mac**. Pour libérer la place : supprimer ce dossier (il sera recréé au besoin).

En ligne de commande : `training/run.sh` (options : `--help`), `radwhisper-cli modeles`, `radwhisper-cli fichier audio.wav --modele perso-…`.

### Optimiser la vitesse
**Atelier ▸ Entraînement ▸ Optimiser la vitesse** (banc d'essai nécessaire) retranscrit le banc d'essai avec plusieurs réglages et mesure pour chacun le temps moyen, le taux de mots erronés et les erreurs graves :
1. longueur du vocabulaire donné à Whisper avant chaque dictée (actuelle, 200 caractères, aucun) : Whisper le relit avant d'écrire, c'est souvent le premier gisement de temps ;
2. avec le meilleur vocabulaire, encodeur et décodeur sur le moteur neuronal ou sur le GPU.

Le réglage le plus rapide **qui ne fait ni plus d'erreurs ni plus d'erreurs graves** que l'actuel est proposé ; rien ne change sans votre accord (**Utiliser le réglage le plus rapide**, ou **Revenir au réglage par défaut**). Équivalent dans `config.json ▸ stt` : `prompt_max_caracteres`, `calcul_encodeur`, `calcul_decodeur`.

## 6 bis. IA externe (Claude) — à la demande
Pour la génération et l'amélioration de comptes rendus, et la correction de texte, RadWhisper peut appeler l'API Claude d'Anthropic (modèle par défaut `claude-haiku-5-5`, réglable dans `config.json` ▸ `ia_externe`).
1. **Clé API** : créer une clé sur console.anthropic.com, puis **menu ▸ IA externe ▸ Clé API…**. Elle est rangée dans le Trousseau macOS.
2. **Atelier ▸ Comptes rendus** :
   - **Générer (IA)…** : comptes rendus fictifs (type, thème, nombre) à lire en lecture guidée ;
   - **Améliorer et mettre en page (IA)** : réécrit le compte rendu sélectionné ; **Revenir à l'original** reste possible.
3. **Corriger la sélection** (`ctrl+alt+c`, ou menu ▸ IA externe) : dans n'importe quelle application, sélectionnez un texte dicté ; il est corrigé, mis en forme et remplacé.
4. **Corriger chaque dictée** (menu ▸ IA externe, désactivé par défaut ; aussi `correction_dictee` dans la config, ou `ia_externe_dictee` dans un profil) : la sortie de Whisper passe par l'IA avant d'être collée (+0,5 à 2 s).

**Personnalisation** (envoyée avec chaque demande : correction, amélioration, génération) :
- **Consignes personnelles** : menu ▸ IA externe ▸ **Consignes personnelles…**, une par ligne (ex. « Écrire TDM et non scanner », « Conclusion en liste numérotée »). Elles sont enregistrées dans `consignes-ia.txt`.
- **Vocabulaire** : les termes de `lexique.json` (vocabulaire et formes corrigées) servent d'orthographe de référence (`envoyer_lexique`).
- **Modèles de style** : dans l'atelier, cochez **« Modèle de style pour l'IA »** (★) sur quelques-uns de **vos** comptes rendus. Jusqu'à `exemples_style` (3 par défaut, maximum 5) sont envoyés, du même type d'examen en priorité. L'IA en imite la forme (rubriques, ponctuation, mise en page), jamais le contenu.
- `radwhisper-cli ia contexte "texte"` affiche exactement ce qui serait envoyé, sans appel réseau.

Garde-fous : si les chiffres, la latéralité ou les négations diffèrent du texte d'origine, la correction est refusée et le texte d'origine est conservé. Pour les comptes rendus améliorés dans l'atelier, le texte est remplacé, mais un avertissement s'affiche. **Seul le texte des actions demandées est envoyé, jamais l'audio.** Avec `"ia_externe": { "actif": false }`, aucune connexion externe n'est possible.

## 7. Outil en ligne de commande (diagnostic)
| Commande | Rôle |
|---|---|
| `dist/radwhisper-cli texte "foie normal virgule rate normale point"` | post-traitement seul |
| `dist/radwhisper-cli fichier dictee.m4a --repeter 3` | transcription d'un fichier et mesure de latence (`--bruit aucun\|doux\|fort\|deepfilter`) |
| `dist/radwhisper-cli fichier dictee.m4a --continu [--pause 700]` | simule la dictée au fil de l'eau : découpage aux pauses, texte de chaque morceau |
| `dist/radwhisper-cli telecharger` | pré-téléchargement du modèle |
| `dist/radwhisper-cli llm "texte"` | test du niveau 2 |
| `dist/radwhisper-cli ia corriger "texte"` · `ia generer IRM "genou" 2` | IA externe (clé : Trousseau ou `ANTHROPIC_API_KEY`) |
| `dist/radwhisper-cli ia contexte "texte"` | Affiche les consignes personnalisées qui seraient envoyées (aucun appel) |
| `dist/radwhisper-cli modeles` | modèles personnalisés et modèle actif |
| `dist/radwhisper-cli echantillon audio.wav "texte"` | ajout d'un exemple d'entraînement |

## 8. Développement
```
Sources/RadWhisperCore/    logique pure (commandes, typographie, lexique, modèles, garde-fous) — compile aussi sous Linux
Sources/RadWhisperEngine/  WhisperKit, client LLM local, fichiers de configuration
Sources/RadWhisper/        application : barre des menus, raccourcis, micro, collage, accessibilité, HUD, HID
Sources/radwhisper-cli/    outil de diagnostic
Tests/RadWhisperCoreChecks vérifications : swift run rw-checks
Defaults/                  config.json, lexique.json, macros/ (copiés au premier lancement)
training/                  entraînement LoRA + conversion CoreML (Python, lancé par l'atelier)
.gitea/workflows/ci.yml    CI sur le runner macOS : vérifications, build, test audio de bout en bout, artefact
.gitea/workflows/entrainement.yml  chaîne d'entraînement complète (whisper-tiny, voix de synthèse)
```
Lancer les vérifications :
```bash
swift run rw-checks
```
Choix d'architecture : voir [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## 9. Confidentialité
- La transcription et le post-traitement se font sur la machine. Le seul accès réseau est le **téléchargement initial du modèle** (Hugging Face), à désactiver ensuite avec `hors_ligne`.
- Le LLM local (niveau 2) n'est joignable qu'en boucle locale.
- L'IA externe (section 6 bis) n'est appelée que sur votre action ou si vous activez la correction de chaque dictée ; seul du texte est envoyé : le texte à traiter, vos consignes, votre vocabulaire et les comptes rendus que vous avez cochés comme modèles de style.
- Le texte dicté n'est **jamais journalisé** (`journaliser_texte` est à `false` par défaut), et l'historique reste en mémoire.
- L'audio des dictées n'est jamais écrit sur disque. Seuls les exemples que vous validez dans l'atelier sont conservés, dans `entrainement/` (exclu des sauvegardes Time Machine), et restent sur le Mac.
