# CleanDisk Pro (DiskCleaner Pro)

[![Vérification et build Windows](https://github.com/N1c-0s/CleanDiskPro/actions/workflows/build.yml/badge.svg)](https://github.com/N1c-0s/CleanDiskPro/actions/workflows/build.yml)

Nettoyeur de disque avancé pour **Windows 10 / 11**, avec interface graphique. Il va plus loin que l'outil « Nettoyage de disque » de Windows. Rien à installer : il utilise PowerShell, déjà présent sur Windows.

## Aperçu

Captures prises automatiquement par l'autotest sur Windows, à chaque version :

![Onglet Nettoyage](docs/capture-nettoyage.png)

![Onglet Carte du disque](docs/capture-carte.png)

## Installation

**Le plus simple : l'application .exe**

1. Ouvrez la page [**Releases**](https://github.com/N1c-0s/CleanDiskPro/releases/latest) et téléchargez **`DiskCleanerPro.exe`**.
2. Double-cliquez dessus, puis acceptez la demande administrateur.

> L'exécutable n'est pas signé. Si Windows SmartScreen affiche « Windows a protégé votre ordinateur », cliquez sur **Informations complémentaires**, puis sur **Exécuter quand même**.

**Ou la version script**

1. Téléchargez `DiskCleanerPro-script.zip` depuis la même page (ou **Code → Download ZIP**), puis décompressez-le.
2. Double-cliquez sur **`Lancer DiskCleaner Pro.bat`**.
3. Acceptez la demande administrateur. Sinon, l'outil démarre en mode limité et certains éléments sont grisés.

> Si Windows bloque le script : clic droit sur `DiskCleanerPro.ps1` → Propriétés → **Débloquer**.

## Fonctionnalités

- **Analyse avant nettoyage** : l'outil affiche la taille récupérable de chaque élément.
- **Barre de progression** avec pourcentage, temps écoulé et **temps restant estimé**.
- **Windows** : fichiers temporaires, cache Windows Update, optimisation de la distribution, rapports d'erreurs, vidages mémoire, anciens journaux, cache des miniatures, Corbeille.
- **Mises à jour déjà installées** : nettoyage de WinSxS par DISM, avec estimation de l'espace récupérable et option `/ResetBase`.
- **Anciennes installations de Windows** : Windows.old, `$WINDOWS.~BT`, `$WINDOWS.~WS`.
- **Navigateurs** : Chrome, Edge, Brave, Vivaldi, Opera, Firefox, pour tous les profils. Historique et mots de passe sont conservés.
- **Applications** : Discord, Teams, Slack, VS Code, Steam, Spotify.
- **Cartes graphiques** : caches de shaders NVIDIA, AMD et DirectX, restes d'installation de pilotes.
- **Développement** : caches npm, Yarn, pnpm, pip, NuGet, Gradle.
- **Carte du disque** : chaque dossier est un rectangle proportionnel à sa taille. On voit d'un coup d'œil où va l'espace ; un clic ouvre un dossier, un clic droit remonte.
- **Gros fichiers** : liste les fichiers les plus volumineux d'un dossier, avec ouverture de l'emplacement et envoi à la corbeille.
- **Nettoyage planifié** chaque semaine, avec un journal de chaque passage.

## Sécurité

- Seuls les caches et fichiers temporaires sont supprimés. Documents, historique et mots de passe ne sont jamais touchés.
- Les fichiers temporaires de moins de 24 h sont conservés par défaut.
- Les jonctions et liens symboliques ne sont jamais suivis.
- Les fichiers en cours d'utilisation sont ignorés.
- Option : point de restauration avant le nettoyage.
- Les éléments risqués (Corbeille, Windows.old, DISM, Prefetch) sont décochés par défaut.

## Ligne de commande

```powershell
powershell -ExecutionPolicy Bypass -File DiskCleanerPro.ps1 -Auto
```

Nettoie sans interface les éléments recommandés. Le résultat est écrit dans `%LOCALAPPDATA%\DiskCleanerPro\journal.log`.

## Vérification automatique

À chaque modification, GitHub Actions teste le programme sur une vraie machine Windows :

- vérification de la syntaxe et analyse statique (PSScriptAnalyzer) ;
- autotest (`-SelfTest`) : moteur de suppression sur des fichiers de test, protection contre les jonctions, analyse réelle de toutes les catégories, construction de l'interface et captures d'écran ;
- construction de `DiskCleanerPro.exe` (ps2exe) et autotest de l'exécutable.

Pour publier une nouvelle version : créer une release `vX.Y.Z` sur GitHub ; l'exécutable, le zip et les captures sont ajoutés automatiquement.

## Fonctionnement technique

- PowerShell 5.1 avec une interface WinForms.
- Le moteur de scan et de suppression est en C#, compilé au lancement avec `Add-Type`.
- Le travail se fait dans un runspace en arrière-plan, pour que l'interface ne se fige pas.
- La carte du disque utilise l'algorithme « squarified treemap », dessiné par un contrôle WinForms en C#.
