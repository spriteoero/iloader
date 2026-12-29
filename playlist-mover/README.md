# 플리 이사

아이폰의 애플뮤직 보관함에서 플리, 곡, 커버를 읽어 Spotify에 새로 만들어 주는 앱이에요.

- 진행 상황을 저장해서, 멈췄다가 다시 눌러도 이어서 해요.
- 튠마이뮤직으로 이미 옮긴 플리에는 커버만 넣고, 튠마이뮤직이 적은 설명을 지워요.
- 옮기는 동안 소리 없는 오디오를 틀어서, 다른 앱을 쓰거나 화면을 꺼도 계속해요.
- Spotify에 없는 곡은 목록으로 보여줘요.
- 폴더는 Spotify가 앱에 열어 두지 않아서 정리표만 보여줘요.

`build.sh device`는 `build/PlaylistMover.ipa`를 만들어요. macOS와 Xcode가 필요하고, 테스트는
`swiftc Sources/Core.swift Tests/main.swift -o /tmp/t && /tmp/t`로 돌려요.
