# Architecture et choix techniques

## Pourquoi Swift natif plutôt que Python (`rumps` + `mlx-whisper`)

| Critère | Prototype Python | **Swift natif (retenu)** |
|---|---|---|
| Permissions macOS (TCC) | Accordées au **Terminal** ou à l'interpréteur Python, pas à l'application. Un empaquetage avec py2app est fragile avec MLX. | Bundle `.app` avec identifiant propre : les autorisations s'affichent au nom de RadWhisper |
| Raccourcis, collage, accessibilité | Via pyobjc (Quartz, AppKit) : fonctionne, mais chaque appel traverse un pont Objective-C | API natives (`CGEventTap`, `AXUIElement`, `NSPasteboard`) |
| Micro USB et boutons HID | `sounddevice` et `hidapi` : bonnes bibliothèques, mais des dépendances natives à compiler | CoreAudio et `IOHIDManager` intégrés au système |
| Reconnaissance vocale | `mlx-whisper` : excellent sur le GPU | **WhisperKit** (CoreML) : GPU **et** Neural Engine, modèle `large-v3-turbo` optimisé |
| LLM local | `mlx-lm` dans le même processus | Serveur `mlx_lm.server` local (voir plus bas) |
| Distribution | Environnement virtuel, environ 2 Go de dépendances | Un bundle .app autonome et le modèle |
| Vitesse d'itération | Plus rapide | Plus lente, compensée par un cœur testable sans Mac et une CI sur le runner macOS |

Rust a été envisagé. Son principal atout, la portabilité Windows/macOS, est sans objet pour une application destinée à macOS seul, alors que l'accès aux API Apple y est plus verbeux qu'en Swift.

## Pourquoi le LLM passe par un serveur local
`mlx-swift-lm` évolue très vite et sa compilation exige Xcode (pour les shaders Metal). Or le runner de CI n'a que les outils en ligne de commande. `mlx_lm.server` utilise le même moteur MLX, reste sur la machine (seules les adresses de boucle locale sont acceptées) et permet de changer de modèle sans recompiler. Une intégration native de MLX dans l'application reste possible plus tard.

## Découpage
```
RadWhisperCore (Foundation seule, testable sous Linux)
├── Settings        config.json avec commentaires, fusion avec les défauts, profils par application
├── VoiceCommands   commandes → jetons Unicode privés → ponctuation ; nettoyage de la sortie Whisper
├── Lexicon         vocabulaire (amorce Whisper et casse), remplacements, regex protégeant les chiffres
├── Typography      espaces insécables, doublons de ponctuation, majuscules
├── TextPipeline    enchaînement du niveau 1, anti-hallucinations, adaptation au curseur
├── Macros          détection de « insérer modèle … », correspondance approximative, champs [...] (UTF-16)
└── LLMGuard        invites système et garde-fous (chiffres, négations, latéralité, longueur)

RadWhisperEngine (macOS)
├── Transcriber     WhisperKit : chargement unique, chauffe, mémorisation du dossier pour fonctionner hors ligne
├── TextRefiner     client « chat completions » restreint à la boucle locale
└── ConfigStore     ~/Library/Application Support/RadWhisper

RadWhisper (application)
├── DictationController  machine à états : prêt → écoute → traitement → insertion
├── AudioRecorder        AVAudioEngine, conversion en 16 kHz mono, choix du micro, pré-enregistrement
├── HotkeyManager        CGEventTap : push-to-talk sur un modificateur seul, touches, combinaisons
├── HIDManager           IOHIDManager : boutons « page:usage » → actions, mode apprentissage
├── TextInjector         sauvegarde et restauration du presse-papiers, Cmd+V synthétique marqué
├── AccessibilityBridge  texte avant le curseur, sélection des champs [...]
├── HUD                  NSPanel qui ne prend pas le focus, contenu SwiftUI
└── AppDelegate          menu de barre d'état (historique, modèles, autorisations)
```

## Chaîne de traitement
```
Relâchement de la touche
  └─ audio < durée min ou silencieux ? → ignoré
  └─ WhisperKit (langue fr, amorce = vocabulaire)
  └─ « insérer modèle X » ? → modèle X, sélection du premier champ
  └─ Niveau 1 :
       hallucinations (« Sous-titres… Amara.org ») → hésitations
       → « Indication 2. » devient « Indication : »
       → ponctuation Whisper retirée si la ponctuation est dictée (mode auto)
       → commandes → jetons → lexique → rendu → typographie → majuscules
  └─ Niveau 2 (profil ou menu) : LLM local → garde-fous → typographie
  └─ texte avant le curseur (accessibilité) → espace initiale et majuscule
  └─ application toujours au premier plan ? → collage, sinon historique
```

## Points de vigilance connus
- **Accessibilité selon les applications** : la lecture du texte avant le curseur et la navigation entre champs dépendent de ce que l'application expose. Elles fonctionnent avec Cocoa, Chrome et Safari ; c'est partiel dans Word ; souvent absent avec Citrix ou Java. Sans accessibilité, l'application se rabat sur la dernière insertion faite dans la même application.
- **« point » seul** : une liste d'exceptions couvre les usages comme nom commun. Pour une dictée sans ambiguïté, mettez `"point_seul": false` et dites « point final ».
- **Amorce Whisper** : un vocabulaire trop long peut dégrader la transcription. La liste est limitée à environ 600 caractères.
