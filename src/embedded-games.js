export const embeddedGames = [
  {
    slug: 'cs-web',
    title: 'Counter-Attack Web',
    capacity: 2,
    localPort: 5177,
    livePath: '/Counter-Attack-Web/',
    flag: 'VITE_ENABLE_CS_WEB',
    hint: 'Two players and eight bots. The room creator runs the match.',
    pointerLock: true,
  },
  {
    slug: 'prop-hunt',
    title: 'Prop Hunt',
    capacity: 6,
    localPort: 5178,
    livePath: '/prop-hunt/',
    flag: 'VITE_ENABLE_PROP_HUNT',
    hint: 'Two to six players. The room creator runs the match.',
    relayRate: 7,
  },
  {
    slug: 'sniper-duels',
    title: 'Sniper Duels',
    capacity: 4,
    localPort: 5179,
    livePath: '/sniper-duels/',
    flag: 'VITE_ENABLE_SNIPER_DUELS',
    hint: 'Two to four players. The room creator runs the match and can add bots.',
    pointerLock: true,
    fullscreen: true,
    relayRate: 14,
  },
  {
    slug: 'last-shell',
    title: 'Last Shell',
    capacity: 2,
    localPort: 5180,
    livePath: '/last-shell/',
    flag: 'VITE_ENABLE_LAST_SHELL',
  },
  {
    slug: 'jinx-larry',
    title: 'Don\'t Jinx Larry',
    capacity: 6,
    players: '3–6 players',
    localPort: 5181,
    livePath: '/jinx-larry/',
    flag: 'VITE_ENABLE_JINX_LARRY',
  },
  {
    slug: 'board-games',
    title: 'Board Game Night',
    capacity: 6,
    localPort: 5182,
    livePath: '/board-games/',
    flag: 'VITE_ENABLE_BOARD_GAMES',
  },
];

export function embeddedGameUrl(game, local) {
  return local
    ? new URL('/' + game.slug + '/', 'http://127.0.0.1:' + game.localPort)
    : new URL(game.livePath, 'https://vortezler.github.io');
}
