![SmoothScroll: a roda do seu mouse, suave como um trackpad](docs/capa.png)

# SmoothScroll

App de barra de menus para macOS que deixa suave a rolagem de mouses com roda comum (a roda "de cliques"). Trackpad e Magic Mouse ficam como estão, porque já rolam suave.

## Veja a diferença

![Animação: a roda comum pula em degraus, e com o SmoothScroll a página desliza](docs/demo.svg)

## Recursos

- Rolagem suave, com desaceleração gradual
- Aceleração: girar a roda rápido rola mais longe
- Distância por clique (20 a 300 pixels) e suavidade ajustáveis em controles deslizantes
- Sensibilidade do ponteiro para mouses (a mesma dos Ajustes do macOS)
- Janela de teste que identifica os botões e mede o polling rate direto do mouse, sem o limite dos navegadores
- Opção para inverter a direção
- Shift + roda rola na horizontal
- Opção para abrir ao iniciar sessão
- Sem permissão, a roda continua funcionando normalmente, só sem suavizar

## Como compilar

Requer as Command Line Tools da Apple:

```bash
xcode-select --install
```

Depois, para compilar e instalar em `/Applications`:

```bash
./build.sh
```

## Permissões (macOS 27.3 ou mais novo)

Em **Ajustes > Privacidade e Segurança**, ative o SmoothScroll em:

1. **Monitoração de Entrada**
2. **Ignorar Proteção do Sistema e dos Apps**: clique em **+** e escolha o SmoothScroll em Aplicativos

Depois saia do app pelo menu e abra de novo.

O `build.sh` assina o app com o certificado local `SmoothScroll Local Signing`, se ele existir nas Chaves, e assim o macOS mantém as permissões entre versões. Sem o certificado, a assinatura é ad-hoc, e é preciso remover e adicionar o app nas duas listas a cada compilação.

## Como funciona

Um `CGEventTap` intercepta os eventos discretos da roda e descarta o original. No lugar dele, o app gera eventos de rolagem em pixels a cerca de 120 Hz, com desaceleração exponencial. Os eventos contínuos (trackpad e Magic Mouse) passam direto, sem alteração.

O Logi Options+ reenvia a roda dos mouses Logitech como evento contínuo. O SmoothScroll reconhece esses eventos pelo processo de origem e também os suaviza, então os dois podem ficar abertos juntos.

O código está em [`Sources/main.swift`](Sources/main.swift) e a janela de testes em [`Sources/MouseTests.swift`](Sources/MouseTests.swift).
