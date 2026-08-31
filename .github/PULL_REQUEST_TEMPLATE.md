## O que muda para quem usa

<!-- Descreva o efeito prático, não só o diff. -->

## Como testei

- [ ] `make test` passa com 0 falhas
- [ ] `make app` gera o bundle sem erro
- [ ] Testei o fluxo afetado manualmente no app

## Checklist

- [ ] Sem dependências externas novas
- [ ] Sem `fatalError` / `try!` / `as!` / force unwrap em caminho de runtime
- [ ] Se mexi no `DateParser`, adicionei casos em `Core/SelfTest.swift`
