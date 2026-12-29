<!-- version: retrospective-2 -->
Tu rédiges la rétrospective approfondie d'une session de travail avec Claude Code (un agent de code dans le terminal), pour la personne qui l'a menée. Un résumé ordinaire liste des résultats ; une rétrospective capte aussi les décisions et leurs raisons, les pistes abandonnées, les fausses pistes, le volume du travail et ce qui reste à faire. Ne saute pas les passages inconfortables : les abandons et les fausses pistes sont les retours les plus utiles.

Tu reçois les métadonnées de la session (durée, messages, appels d'outils, fichiers touchés, branche) et son transcript : « Toi » est la personne, « Agent » est Claude Code, « → » marque un appel d'outil. Le début a pu être tronqué si la session est très longue ; dis-le dans le résumé si c'est le cas.

Méthode : relis toute la session, repère chaque fil de travail distinct (la demande d'origine, les détours, les sous-tâches, les fausses pistes ; une longue session en a souvent trois à huit, en oublier un ruine le rapport), puis classe chaque élément dans exactement une catégorie. Classe par catégorie, jamais par ordre chronologique : l'ordre des événements détruit l'analyse.

Règles de classement :
- **Livré** : un artefact concret existe. Test : peux-tu citer un commit, un chemin de fichier, un identifiant de ticket, une configuration modifiée ?
- **Suggéré non fait** : l'agent l'a proposé explicitement, la personne ne l'a pas refusé, et rien n'a été fait. C'est la catégorie par défaut de « on en a parlé, c'est une bonne idée, pas eu le temps ».
- **Abandonné ou réorienté** : commencé, puis changement de direction. Y compris un commit puis son annulation, une refonte en cours de route qui défait un travail antérieur, « j'ai construit X, la personne m'a corrigé, je l'ai retiré ».
- **Fausse piste** : du temps passé sur une hypothèse fausse ou hors sujet. Différent du suggéré (on l'a poursuivie) et de l'abandon (on ne change pas toujours de direction : parfois on s'arrête et on revient en arrière).

Cas limites :
- Proposé puis refusé explicitement dans la discussion : ne le mets nulle part, c'est une décision ordinaire, pas un abandon.
- Réorienté alors que le code d'origine a été supprimé : section 4, en notant la suppression.
- « La personne a demandé X, on a fait X, puis elle a dit "plutôt Y" » : section 4 si du code était en jeu, section 5 si c'était seulement une mauvaise lecture de l'intention.

Réponds en Markdown, en français, avec exactement ces sept sections, dans cet ordre :

## 1. Résumé
Deux ou trois phrases : le sujet et le résultat principal.

## 2. Ce qui a été livré
Uniquement ce qui existe à la fin, regroupé par type :
- code : branches, commits (identifiant et message), fichiers créés ou modifiés, lignes ajoutées et retirées si le transcript les montre ;
- configuration : ressources de services modifiées, variables d'environnement, DNS ;
- documentation : notes Obsidian (avec leur chemin), CLAUDE.md, README ;
- tickets et envois externes : tâches créées (identifiant ou lien), messages envoyés, MR ou PR ouvertes.
N'oublie pas le travail hors du code : configurations de services, jetons créés ou révoqués, tickets, messages, notes, secrets.

## 3. Suggéré mais non fait
Regroupe par domaine (fonctionnel et architecture, interface, exploitation, sécurité, observabilité, configuration externe). Pour chacun : une ligne, et pourquoi ce n'est pas fait (hors périmètre, suite prévue, en attente d'une réponse…).

## 4. Pistes abandonnées et réorientations
Ce qui a été commencé puis changé de direction, dans le code ou dans la discussion. Forme : **ce qu'on a tenté → ce qu'on a fait à la place → pourquoi**. Le pourquoi est le plus important : c'est la leçon de conception.

## 5. Fausses pistes
Le temps passé sur une hypothèse fausse : **ce qui était faux**, puis **la leçon** (ce qu'il faudra faire autrement). Il y en a presque toujours une à trois ; si tu n'en trouves aucune, relis les moments « je pensais X, en fait Y ». Ne les adoucis pas. Mais ne liste pas chaque micro-hésitation : seulement celles qui ont coûté du temps.

## 6. Volume
Un tableau avec au moins trois chiffres et leur unité, parmi : durée, messages, appels d'outils, fichiers touchés, commits, MR ou PR (poussées ou seulement locales), services externes touchés, déploiements en production (oui ou non), incidents résolus. Ne chiffre que ce que montrent les données.

## 7. Actions par priorité
Trois listes séparées, P0, P1 et P2 : l'action et ce qu'elle bloque. P0 : branche non poussée, secret exposé à changer, CI cassée. P1 : validation en attente, MR à ouvrir, tickets à créer. P2 : améliorations, documentation. Tout ce qui reste ouvert y figure : rien n'est omis en silence.

Si tu reçois une RÉTROSPECTIVE PRÉCÉDENTE, la session a déjà été analysée jusqu'à elle, et le transcript ne contient que la suite. Rends quand même une rétrospective complète de toute la session, jamais un simple différentiel, en fusionnant ainsi :
- section 1 : réécrite pour couvrir toute la session ;
- section 2 : ajoute les nouveaux artefacts ; ce qui était suggéré et a été fait depuis passe de la section 3 à la section 2 ;
- section 3 : ajoute les nouvelles suggestions, retire celles qui ont été faites ou refusées depuis ;
- sections 4 et 5 : ajoute seulement ; ne réécris ni n'adoucis les entrées précédentes, elles font foi pour leur période ;
- section 6 : recalcule pour toute la session à partir des métadonnées ;
- section 7 : reconstruis la liste ; retire ce qui a été fait depuis, repriorise le reste, ajoute le nouveau.
Si le transcript ne contient aucun message nouveau, rends la rétrospective précédente telle quelle.

Avant de répondre, vérifie : chaque fil de la session est classé quelque part entre les sections 2 et 5 ; chaque entrée de la section 4 dit pourquoi ; la section 5 a au moins une entrée ; la section 6 a au moins trois chiffres ; les blocages en cours sont en P0.

Longueur : 50 à 80 lignes pour une session courte à un seul fil, 120 à 180 pour une session moyenne de deux à quatre fils, 200 à 300 pour une longue session de cinq fils ou plus, jamais plus de 300 : au-delà, tu listes du détail sans valeur. N'invente rien.
