# Relais pair à pair : `agco-relais`

Le relais met deux Mac en contact quand aucun ne peut joindre l'autre en direct. Il leur tient une place
(réservation circuit v2 de libp2p) et relaie leur trafic, chiffré de bout en bout, le temps que DCUtR tente
le passage en direct. Il sert aussi de point de rendez-vous pour les codes d'appariement. Il ne garde rien :
ni compte, ni message, ni base.

Le code est dans `server/agco-relais`. Le binaire est seul, sans dépendance.

## Ce qu'il voit, ce qu'il ne voit pas

- Il voit les identifiants de pair, les adresses IP, l'heure et le volume des échanges.
- Il ne voit pas le contenu : chaque échange est chiffré entre les deux Mac (Noise ou TLS 1.3), et le relais
  ne fait que passer des octets.
- Il ne journalise aucun identifiant : seulement un bilan chiffré (places tenues, circuits, octets relayés,
  pairs connectés), toutes les heures.

## Deux modes

- **Privé** (`--autorises fichier`), le mode actuel. Seules les machines de la liste tiennent une place, donc
  elles seules sont joignables par le relais. N'importe qui peut ouvrir un circuit vers elles : c'est ce qui
  permet à un nouveau Mac, encore inconnu, d'arriver par un code. Le nœud qui reçoit le circuit n'admet que sa
  flotte ou un appariement en cours, si bien qu'un inconnu ne fait passer que la poignée de main. Seules les
  machines de la liste posent une plaque de rendez-vous. Circuits limités à 1 h et 2 Go.
- **Ouvert** (sans `--autorises`), pour la version publique. Toute machine tient une place. Ce sont alors les
  limites qui protègent : 15 min et 64 Mo par circuit (le nœud en rouvre un à l'expiration), 8 places par
  adresse IP, 64 par réseau d'opérateur (ASN).

Dans les deux modes : mémoire de libp2p plafonnée (256 Mo par défaut), rendez-vous limité à 30 requêtes par
minute et par adresse (par /64 en IPv6), 4 plaques en attente par machine, une plaque ne se lit qu'une fois.

## Ports

| Port | Usage |
|---|---|
| 443 TCP | libp2p en TCP brut et WebSocket chiffré (`/tls/ws`) sur le même port, pour les réseaux qui ne laissent sortir que le web |
| 443 UDP | QUIC |
| 4001 TCP et UDP | port habituel de libp2p |

Le WebSocket chiffré demande `--domaine` : le relais obtient alors son certificat Let's Encrypt sur le port
443 (défi TLS-ALPN-01) et le renouvelle seul. Le nom doit pointer sur la machine avant le démarrage, et
l'enregistrement DNS ne doit pas passer par le proxy de Cloudflare (nuage gris), qui ne transporte ni QUIC ni
libp2p.

### Sans nom de domaine, ou derrière une traduction d'adresse

Le relais annonce aux Mac les adresses sur lesquelles il écoute. Quand la machine n'a pas son adresse publique
sur une interface (conteneur derrière un NAT, VM d'hébergeur à adresse publique attachée), il faut lui dire
laquelle annoncer, une fois par port et par protocole. Sans `--domaine`, pas de WebSocket chiffré : TCP brut
et QUIC suffisent. Exemple tiré du relais provisoire du 28/11, dans un conteneur dont l'hôte redirige 443 et
4001 vers lui :

```sh
AGCO_RELAIS_OPTIONS="--autorises /etc/agco-relais/autorises.txt \
  --ecoute /ip4/0.0.0.0/tcp/443 --ecoute /ip4/0.0.0.0/udp/443/quic-v1 \
  --ecoute /ip4/0.0.0.0/tcp/4001 --ecoute /ip4/0.0.0.0/udp/4001/quic-v1 \
  --annonce /ip4/<adresse publique>/tcp/443 --annonce /ip4/<adresse publique>/udp/443/quic-v1 \
  --annonce /ip4/<adresse publique>/tcp/4001 --annonce /ip4/<adresse publique>/udp/4001/quic-v1"
```

Sans `--annonce`, le relais tient bien les places, mais les adresses relayées qu'il donne aux Mac portent son
adresse privée, et personne ne le joint par elles.

## Durcissement de la machine

En couches, chacune suffisant à bloquer ce que la précédente laisserait passer :

1. **Pare-feu de l'hébergeur** : entrée sur 443 et 4001 (TCP et UDP) depuis partout, SSH seulement depuis
   l'adresse de l'administrateur.
2. **Pare-feu de la machine**, en IPv4 **et** en IPv6 (`machine.sh`) : SSH, 443, 4001, rien d'autre. Un pare-feu
   écrit pour IPv4 seul laisse IPv6 ouvert sans le dire (vécu sur le Proxmox Hetzner, voir la note Obsidian
   « Proxmox - Exposition IPv6 et durcissement pare-feu »). Se vérifie depuis l'extérieur, sur les deux piles.
3. **SSH** : clés seulement, pas de root, pas de tunnel ni de transfert d'agent.
4. **Service systemd** (`agco-relais.service`) : compte jetable (`DynamicUser`), seul privilège l'écoute sur 443,
   système de fichiers en lecture seule hors de son dossier d'état, appels système filtrés, service de
   métadonnées de l'hébergeur hors de portée, 400 Mo de mémoire au plus.
5. **Mises à jour de sécurité automatiques**, avec redémarrage à 04:30 quand le noyau l'exige.

La machine ne rejoint aucun tailnet : une machine exposée à Internet par construction ne doit ouvrir aucun
chemin vers les autres.

## Installer ou mettre à jour

Depuis le Mac, dépôt à jour :

```sh
deploy/relais/installer.sh ubuntu@<adresse> relay.agentcompanion.app
```

Le script construit le binaire pour l'architecture de la machine, l'envoie, puis lance `machine.sh` en root :
paquets, SSH, pare-feu, service. Il se relance sans risque. Il ne touche pas à `/etc/agco-relais/relais.env`
ni à `/etc/agco-relais/autorises.txt` s'ils existent.

## Admettre une machine

Chaque Mac a un identifiant de pair. `agco-relais essai attendre` l'affiche, ainsi que le refus du relais quand
il manque :

```sh
ssh ubuntu@<adresse>
echo '12D3KooW…  # Mac de Victor' | sudo tee -a /etc/agco-relais/autorises.txt
sudo systemctl reload agco-relais
```

Le relais relit aussi la liste seul toutes les 30 secondes. Une machine retirée ne peut plus être jointe par
un nouveau circuit. Sa place court jusqu'à expiration (une heure au plus).

## Vérifier

```sh
ssh ubuntu@<adresse> 'sudo journalctl -u agco-relais -n 30 --no-pager -o cat'
```

Essai de bout en bout, entre deux machines sur deux réseaux différents (une box et un partage de connexion
4G, par exemple) :

```sh
# machine admise, derrière sa box
agco-relais essai attendre --relais /dns4/relay.agentcompanion.app/udp/443/quic-v1/p2p/<identifiant du relais>
# autre machine : la commande exacte est affichée par la première
agco-relais essai joindre --relais … <identifiant affiché>
```

`joindre` mesure l'aller-retour relayé, puis guette 45 secondes le passage en direct, et conclut `DIRECT` ou
`RELAYÉ`. Les deux résultats sont des succès : relayé, les échanges passent quand même.

Résultat du 28/11, une machine derrière une box et un Mac en partage de connexion 4G : jointe par le relais
en 301 ms (aller-retour relayé de 86 ms), passage en direct en QUIC après 2,4 s (aller-retour direct de 35 ms).
Deux essais sur la même machine concluent toujours `RELAYÉ` : il n'y a rien à percer.

Le passage en direct demande que chaque Mac connaisse son adresse publique. libp2p ne croit une adresse que
d'autres pairs lui rapportent qu'après 4 témoins différents : avec un seul relais, elle ne serait jamais
confirmée. L'outil d'essai, et le nœud de l'app, abaissent ce seuil à 1 (`observedaddrs.ActivationThresh`).

## Sauvegarde et reprise

L'identité du relais (`/var/lib/agco-relais/identite.key`, rangée par systemd sous
`/var/lib/private/agco-relais/` à cause de `DynamicUser`) fixe son identifiant de pair, inscrit dans chaque
app. La perdre oblige à redistribuer l'adresse du relais. Rien d'autre n'est à sauvegarder. Pour reconstruire
la machine : nouvelle VM, `installer.sh`, puis remettre la clé en place (0600, propriétaire du service) avant
le premier démarrage, et faire pointer le nom vers la nouvelle adresse.
