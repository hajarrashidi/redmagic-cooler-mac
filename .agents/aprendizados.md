# Aprendizados do Projeto Smart Cooler Control

## [AL-COOLER-001] Oscilação e Chattering por Sliders Contínuos e Heartbeat BLE
* **Erro:** Ventoinha ligando e desligando em ciclos curtos e soluços de PWM a cada 30 segundos no REDMAGIC Cooler 5 Pro.
* **Causa-Raiz:** 
  1. Sliders contínuos livres permitiam o usuário colocar Shutoff e Engage em faixas coladas (ex: 37°C e 39°C), criando um loop oscilatório inevitável.
  2. O heartbeat BLE de 30 segundos reescrevia cegamente o comando de modo `1011` (`0x02`), resetando a eletrônica PWM do motor físico.
* **Solução Permanente:** 
  1. Deduplicação de escritas idênticas em `RedMagicDriver.swift` via cache de estado.
  2. Transição para o motor determinístico Step-Ladder em `AutopilotPolicy.swift` com patamares discretos (50°, 60°, 65°, 70°C) e folgas amplas de histerese assimétrica (até 8°C no Tier 1: liga em 50°C e só solta em 42°C).
  3. Hard cutoff de condensação `< 36.0°C` em todos os modos com re-arm em $\ge 38.0^\circ\text{C}$.

## [AL-COOLER-002] Dwell de Velocidade Térmica (dT/dt)
* **Erro:** Transição rápida de step-down por encerramento de carga pesada não completava em 3s e revertia para o dwell lento de 20s.
* **Causa-Raiz:** Quando a temperatura caía abruptamente (ex: 57°C -> 45°C) e estabilizava no tick seguinte, $dT/dt$ tornava-se 0.0°C/s, fazendo a checagem instantânea desarmar o bypass de velocidade.
* **Solução Permanente:** Persistir o estado no flag `pendingIsFastDwell = true` associado ao `pendingTier`, garantindo que o dwell acelerado de 3s permaneça ativo até a conclusão do step-down.

## [AL-COOLER-003] Comutação Manual Med -> Max no REDMAGIC 5 Pro e Sincronização do Slider
* **Erro:** No modo Manual, passar o slider de Med para Max não aumentava a potência ou o slider voltava para Med.
* **Causa-Raiz:** 
  1. O firmware do REDMAGIC Cooler 5 Pro possui chave binária na característica `0x1011` (`0x02` = ON, `0x03` = OFF). Ao enviar `0x08` (modo Max), o firmware rejeitava o comando e resetava para OFF ou ignorava.
  2. Como o 5 Pro reporta sempre `0x02` quando ligado, o método `step(matching:)` filtrava apenas passos com `mode == .medium`, ignorando os passos de Max e forçando o medidor a voltar para Med.
  3. A lista de passos anterior continha rotações que não subiam até 100% (paravam em 80%).
* **Solução Permanente:** 
  1. `RedMagicDriver.swift` envia estritamente `0x02` quando `mode.isOn` para o 5 Pro, modulando a potência 100% via PWM na característica `0x1012`.
  2. `CoolingSliderView.steps` reorganizado com rotação estritamente crescente (0%, 40%, 50%, 60%, 65%, 75%, 80%, 85%, 95%, 100%).
  3. `step(matching:)` sincroniza pela velocidade real da ventoinha (`fanPercent`) através dos passos ativos, garantindo que 100% permaneça em Max sem regressão.

## [AL-COOLER-004] Sobreposição no Cabeçalho de Status e Escala Térmica de LED (Azul-Amarelo-Laranja-Vermelho)
* **Erro:** A versão `v3.1` saía desenhada por cima do nome do modelo do Mac (`MacBook Air`) no topo do menu bar, e o LED no modo térmico ficava verde/vermelho em repouso em vez de azul.
* **Causa-Raiz:** 
  1. `StatusCardView.swift` renderizava Título, Versão, Modelo e Estado Térmico todos em uma única linha horizontal de 330pt, causando colisão direta quando o texto da esquerda encontrava o da direita.
  2. `AutopilotPolicy.swift` usava uma interpolação antiga restrita a Verde -> Vermelho. Em repouso ou temperatura mínima, o hardware nunca recebia Azul, transmitindo sensação incorreta de calor.
* **Solução Permanente:** 
  1. No `StatusCardView.swift`, separou-se a Linha 1 (Marca à esquerda + Versão à direita) da Linha 2 (Temperatura grande à esquerda + Modelo e Estado empilhados com folga à direita).
  2. Em `AutopilotPolicy.swift`, implementou-se a escala térmica de 4 quadrantes contínuos calibrada por família de Mac (Air, Pro, Studio): Azul (< 48°C) -> Amarelo (48°C-60°C) -> Laranja (60°C-70°C) -> Vermelho (≥ 80°C).

## [AL-COOLER-005] Reset de LED RGB no Hardware MCU em Trocas de Modo e Supressão de Escrita BLE
* **Erro:** Ao alternar de Turbo (Máximo) para Auto, o LED físico no cooler ficava travado em Vermelho indefinidamente em vez de voltar para o Azul da temperatura.
* **Causa-Raiz:**
  1. O MCU interno dos coolers (especialmente REDMAGIC 5 Pro e Black Shark) reseta sua eletrônica de iluminação para o perfil de fábrica (estático/pulsante vermelho) toda vez que recebe comando de modo de refrigeração na característica principal (`0x1011`).
  2. O `LedController` utilizava cache em `lastWrittenColor` para evitar escritas BLE redundantes. Ao voltar para Auto, como a temperatura do Mac continuava fria (ex: Azul), `color == lastWrittenColor` retornava `true` e suprimia silenciosamente o envio do pacote `0x1013`, deixando o LED preso no padrão do hardware.
  3. Comandos de LED enviados simultaneamente com a comutação de modo colidiam com a escrita de ventoinha (`0x1012`) que possui delay de ~200ms no firmware.
  4. O heartbeat periódico de 30 segundos chamava apenas `reassertCurrentSettings()` (refrigeração), nunca re-afirmando o LED.
* **Solução Permanente:**
  1. Criado `invalidateCache()` em `LedController.swift` e parâmetro `force: Bool = false` em `updateAutoColor` para furar o cache em reaplicações explícitas.
  2. Criado `scheduleLedReassertion(delay: 0.35)` em `AppDelegate.swift`, cancelando dispatches anteriores e enviando o comando de LED 350ms após as escritas de refrigeração assentarem.
  3. `scheduleLedReassertion()` disparado em todas as transições de modo (`selectMode`, `applyManualStep`, `turnOff`).
  4. Adicionada re-afirmação periódica de LED no heartbeat de 30s (`led.reapply(dieC:autopilot:)`), tornando a recuperação de hardware 100% autônoma e imune a quedas ou resets de firmware.

## [AL-COOLER-006] Calibração Realista do Envelope Térmico Apple Silicon (Amarelo apenas > 65°C)
* **Erro:** No MacBook Air, temperaturas nominais de 50°C a 55°C (onde a ventoinha mal precisa rodar) exibiam texto e LED em Amarelo, gerando falsa sensação de alerta/aquecimento.
* **Causa-Raiz:** O limiar inferior de Amarelo estava fixado muito baixo (48°C / 50°C). Em chips Apple Silicon (M1 a M4), 45°C a 60°C é operação de repouso / carga leve sem risco térmico.
* **Solução Permanente:** 
  1. Calibrado `MacThermalProfile` em `AutopilotPolicy.swift`: Azul (< 65°C), Amarelo (65°C – 75°C), Laranja (75°C – 85°C), Vermelho (≥ 88°C).
  2. Alinhado `UIStyle.heatColor` para refletir estritamente essa regra: temperaturas até 64.9°C permanecem no Azul Puro / Nominal.

## [AL-COOLER-007] Blindagem de Drivers Multi-Brand, RunLoop AppKit e Decodificação Subzero
* **Erro:** 
  1. Cooler Black Shark 5 Pro ("BR42-Cooler", 35W) era mapeado para 4 Pro (27W) por colisão do caractere "4".
  2. Leitura de temperatura negativa da face fria (-2°C / `0xFE`) dava overflow para +254°C na telemetria.
  3. Sensor Hall gravava log a cada 2s sem mudança de status.
  4. Timers de telemetria e polling congelavam enquanto o menu NSMenu do AppKit permanecia aberto.
  5. Pressão térmica do macOS `.serious` não impunha piso de refrigeração mínimo no Autopilot.
* **Causa-Raiz:**
  1. `DeviceProfile.matching` checava `contains("4")` genericamente antes de prefixos de modelo.
  2. Cast sem sinal `Int(bytes[2])` em vez de complemento de dois (`Int8(bitPattern:)`).
  3. Falta de retenção do último estado do sensor Hall.
  4. `Timer.scheduledTimer` registra apenas no `RunLoop.Mode.default`, que é pausado pelo AppKit durante tracking de menu.
  5. Falta de clamp de tier baseado no `ProcessInfo.thermalState`.
* **Solução Permanente:**
  1. Criada desambiguação estrita `matchBlackShark` checando "5" e "br42" prioritariamente.
  2. Decodificação signed `Int(Int8(bitPattern: bytes[2]))` com validação `> -30 && < 60` em todos os drivers.
  3. Logging por transição de estado (`lastReportedAttached`) no sensor Hall.
  4. Registro explícito de todos os timers em `RunLoop.main, forMode: .common`.
  5. Enforced floor: `thermalState == .serious` garante no mínimo Tier 2 (Balanced, 60% fan).

## [AL-COOLER-008] Auditoria Profunda de Ciclo de Vida BLE, Reset de Standby, Timers de Menu e Sincronização de Modos
* **Erro:**
  1. Entrar em `Auto` ou sair do Safety Governor abaixo de 50°C (ex: 38°C–49.9°C) ativava indevidamente o cooler em `Tier 1 (40%)` em vez de permanecer em `Standby`.
  2. `runAutopilot()` executava desconectado ou no meio da descoberta GATT, gerando 32 erros `modeChar is nil` / `fanChar is nil` e dessincronizando `ble.mode`.
  3. Loop de reconexão com o cooler desligado gravava 3 linhas a cada 13s (~2.328 linhas em < 3h), apagando o histórico real do `~/.cooler.log`.
  4. `scanSettleTimer` e `connectTimeoutTimer` usavam `Timer.scheduledTimer` (modo `.default`), congelando o scan de dispositivos enquanto o `NSMenu` permanecia aberto.
  5. Leitura de `0x1011` (`0x02` binário no REDMAGIC 5 Pro) sobrescrevia `ble.mode` para `.medium`, e `onConnected()` / `macDidWake()` falhavam em restaurar modos `.turbo`/`.manual` e o LED térmico (`autopilot: nil`).
  6. Seção `Light` ficava oculta em `Auto Standby` mesmo com o anel RGB físico aceso, e `installUpdateNow()` desligava o cooler sem abrir o navegador quando a release continha apenas `.zip` (`dmgURL == nil`).
* **Causa-Raiz:**
  1. `AutopilotPolicy.resetStandby` tinha default `isStandby: Bool = false`, plantando `.tier1_low` abaixo do gatilho de 50°C.
  2. Falta de guard `ble.isConnected` em `runAutopilot()` e em `CoolerBLEManager.apply` / `setLight`, somada a leituras iniciais concorrentes em `0x1011`/`0x1012`.
  3. Ausência de backoff e supressão de logs repetitivos após o primeiro timeout de reconexão em background.
  4. AppKit roda menus abertos em `RunLoop.Mode.eventTracking`, exigindo `RunLoop.main.add(..., forMode: .common)`.
  5. Falta de helper unificado de restauração de hardware (`syncHardwareToActiveMode`) e de passagem de `dieC`/`autopilot` em `led.reapply`.
* **Solução Permanente:**
  1. Default `resetStandby(isStandby: Bool = true)` garantindo `Standby` abaixo de 50°C e step-up imediato apenas $\ge 50^\circ\text{C}$.
  2. Guard estrito `ble.isConnected` em `runAutopilot` / `CoolerBLEManager`, preservação do modo lógico no readback `0x02` do 5 Pro e cancelamento de `DispatchWorkItem` pendente no `BlackSharkDriver`.
  3. Backoff progressivo (5s -> 20s) e supressão silenciosa de logs repetitivos de timeout com o cooler desconectado da tomada.
  4. Todos os timers de scan e watchdog registrados explicitamente em `RunLoop.Mode.common`.
  5. `syncHardwareToActiveMode(force: true)` unificando `onConnected()`, `macDidWake()` e `reapplyActiveMode()`, controles `Light` visíveis sempre que `connected`, piso inteiro `floor` em `SystemInfo.formatTemp`, `UIStyle.heatColor` unificado ao `MacThermalProfile` e fallback limpo para `openReleasePage()` quando `dmgURL == nil`.

## [AL-COOLER-009] Calibração de Liberação de Standby do Mac Air, Filtro Anti-Spike de Standby (4s) e Desacoplamento de Colisão GATT do LED RGB (0x1013)
* **Erro:**
  1. O cooler ficava preso em `Tier 1 (40%)` indefinidamente em repouso mesmo com o Mac estável a 46°C–49°C após qualquer pico térmico anterior.
  2. Micro-picos transitórios de 1 segundo (ex: 50.1°C ao abrir uma aba de navegador) ativavam imediatamente o cooler de Standby para Tier 1.
  3. LED físico do REDMAGIC 5 Pro acendia no vermelho padrão de boot ao ligar o cooler, mesmo com o software comandando azul `RGB(0, 100, 255)`.
* **Causa-Raiz:**
  1. `tier1ReleaseC` estava configurado em `42.0°C` (histerese excessivamente ampla de 8°C). Em Macs de refrigeração passiva (MacBook Air), a temperatura die estabiliza naturalmente entre 43°C e 47°C em repouso ambiente, tornando 42.0°C inalcançável e aprisionando o cooler ligado para sempre.
  2. Ausência de filtro temporal de confirmação no gatilho Standby -> Tier 1 (0s dwell no step-up imediato para qualquer amostra transitória $\ge 50^\circ\text{C}$).
  3. `scheduleLedReassertion()` invalidava o cache do LED (`lastWrittenColor = nil`) dentro de `runAutopilot()`. Logo em seguida em `tick()`, `led.updateAutoColor()` via `lastWrittenColor == nil` e disparava `0x1013` concorrentemente no mesmo milissegundo em que `0x1011` era escrito. O MCU do 5 Pro recebia `0x1011` (power ON), reiniciava o anel RGB para o vermelho padrão de fábrica e descartava a escrita simultânea de `0x1013`. Além disso, faltava readback em `0x1013` para inspecionar os bytes gravados no hardware.
* **Solução Permanente:**
  1. Ajustado `tier1ReleaseC = 46.0°C` em `Config.Autopilot` (faixa de histerese limpa de 4°C: liga a 50°C, desliga abaixo de 46°C, liberando perfeitamente o MacBook Air em idle).
  2. Adicionado `standbyWakeDwellSeconds = 4.0s` no gatilho Standby -> Tier 1: temperaturas de 50°C–59.9°C devem se sustentar por 4 segundos antes de ligar o hardware. Cargas quentes urgentes ($\ge 60^\circ\text{C}$ ou `thermalState >= .serious`) continuam ativando imediatamente (0s dwell).
  3. Desacoplamento temporal estrito do LED: supressão de `updateAutoColor` em `tick()` enquanto `pendingLedWorkItem != nil`, atraso de re-afirmação aumentado para `0.45s` (após os `0.20s` do PWM de ventoinha) com limpeza de `pendingLedWorkItem = nil` na conclusão, e leitura/log de retorno em `0x1013` no `RedMagicDriver` e `CoolerBLEManager`.

## [AL-COOLER-010] Protocolo BGR na Característica 0x1013 do REDMAGIC 5 Pro e Remoção de Telemetria Fictícia *(Item 1 superado por [AL-COOLER-013])*
* **Erro:**
  1. O LED físico do cooler REDMAGIC 5 Pro permanecia aceso em vermelho vivo no modo automático mesmo com o Mac frio (38°C–50°C), onde a cor calculada pelo Autopilot é Azul Puro `RGB(0, 100, 255)`.
  2. Questionamento sobre colisão GATT ou necessidade de re-enviar comandos de cor com mais frequência e se isso afetaria a rotação da ventoinha.
  3. Screenshots antigos continham uma linha de telemetria mockada (`❄️ 10°C · 🔥 38°C · ⚡️ 6200 RPM`) inexistente no hardware real.
* **Causa-Raiz:**
  1. *(Superado por `[AL-COOLER-013]`)* — A hipótese de ordem BGR estava invertida: enviar `[04, FF, 64, 00]` colocava `0xFF` no byte 1 (canal Vermelho real `[effect, R, G, B]`), travando o LED físico em vermelho vivo.
  2. A característica de ventoinha `0x1012` é independente da característica de luz `0x1013`. O motor mantém seu PWM ininterrupto. O log já confirmava entregas a cada 30s (`write confirmed`), logo o problema não era falta de repetição nem colisão, e sim os bytes trocados.
  3. O REDMAGIC 5 Pro tem `hasTelemetryStream: false` (não expõe RPM nem sonda térmica interna via BLE).
* **Solução Permanente:**
  1. Ajustado `RedMagicDriver.swift` para enviar bytes em ordem BGR `[effect, color.b, color.g, color.r]` no modelo 5 Pro. Azul `RGB(0, 100, 255)` passa a enviar `[04, FF, 64, 00]`, ativando o canal azul a 100% no hardware.
  2. Telemetria mockada removida definitivamente da interface e dos screenshots oficiais no commit `ea5f4fa4`.

## [AL-COOLER-011] Telemetria Dual CPU + GPU (PMU2 tdie), Caching Persistente de Serviços IOHID e Eliminação de Ponto Cego de IA/Metal
* **Erro:**
  1. Em cargas de Inteligência Artificial (LLMs locais como Ollama/MLX), renderização Metal e 3D, a CPU do Apple Silicon ficava em ~45°C–48°C enquanto a GPU (`PMU2 tdie`) atingia 75°C–85°C, mas o Autopilot mantinha o cooler desligado em Standby por ler exclusivamente os sensores de CPU (`PMU tdie`).
  2. A cada 1 segundo (1 Hz), `ThermalMonitor` recriava o cliente `IOHIDEventSystemClientCreate` e solicitava a lista de serviços do zero, gerando descarte e reconexão XPC 86.400 vezes por dia.
* **Causa-Raiz:**
  1. O código legado filtrava apenas `name.hasPrefix("PMU tdie")`, descartando `PMU2 tdie` (GPU), `PMU tdev` (SoC), bateria e SSD.
  2. Ausência de cache persistente dos ponteiros de serviços do subsistema HID.
* **Solução Permanente:**
  1. Implementada classificação completa de sensores em `ThermalMonitor.swift`: `cpuServices` (`PMU tdie*`), `gpuServices` (`PMU2 tdie*`), `socServices` (`PMU*`), bateria (`gas gauge`) e armazenamento (`nand`/`ssd`).
  2. Temperatura motriz do Autopilot definida como `max(cpuTempC, gpuTempC)`: se a GPU esquentar sob carga gráfica/IA, o cooler sobe imediatamente para os patamares adequados (Tier 2/3/4) sem depender de carga na CPU.
  3. Caching persistente do cliente e dos serviços IOHID com método `invalidateCache()` disparado no despertar (`macDidWake()`).
  4. Interface `StatusCardView` enriquecida: exibe a temperatura de pico motriz em destaque e detalha `CPU XX° · GPU YY°` (com label `GPU Peak` se a GPU for o componente mais quente) e tooltip nativo detalhando todos os subsistemas ao passar o mouse.

## [AL-COOLER-012] Protocolo A0A0 v2 do Black Shark MagCooler 6 Max (BR64): Overclock, Limite USB-PD e LEDs
* **Contexto / Problema:** Suporte inicial do `BlackSharkDriver` cobria apenas Custom Gears (`0x04 0x01..0x05`) e iluminação sólida (`0x09`), sem leitura de potência real (`W`) nem limite por carregador USB-PD, e arriscava interpretar pacotes ACK de escrita (`bytes[2] == 0x00`) como mudança de modo.
* **Descobertas Extraídas do Binário Shark Arsenal (`App.framework`):**
  1. **UUIDs GATT**: Serviço `0000A0A0-3C17-D293-8E48-14FE2E4DA212` com características SIG `0000A001/A002-0000-1000-8000-00805F9B34FB`.
  2. **Telemetria `0x06 0x20`**: além de `coldC` (`bytes[4]`), `hotC` (`bytes[5]`) e `fanRPM` (`bytes[6..7]` LE), reporta `watts` em `bytes[8]` e `inputVoltsTier` em `bytes[9]`.
  3. **Modos & Limite USB-PD**: Overclock (`0x06 0x05 0x00 0x00 0x01 0x00`) exige `inputVoltsTier >= 12` (`>= 30W`). Abaixo disso, é bloqueado; Custom Gears (`0x04 0x01..0x05`) limitam em `1` (`< 9`), `3` (`9..11`), `4` (`12..14`) e `5` (`>= 15`).
  4. **Consultas vs ACKs**: Respostas de escrita usam `bytes[2] == 0x00` (apenas ACK); somente quadros `bytes[2] == 0x08` refletem estado real de modo de trabalho (`0x05 0x08`) ou mesa (`0x07 0x08`).
  5. **Efeitos LED (`0x10 0x01 0x10`)**: `0x07` (`1300`) = Rainbow; `0x0A` (`7000`) com `colorCount = 0x09` = Colorful Breath; `0x0A` com `colorCount = 0x01` = Monochrome Breath; `0x09` (`255`) = Solid; `[0x05, 0x01, 0x00, 0x00, 0x03]` = Off.
* **Solução Permanente:** Implementados `BR64WorkMode`, throttling dinâmico por USB-PD com reaplicação automática quando a fonte negocia potência superior, diferenciação estrita `0x08` vs `0x00`, exibição de `Frio / Hot / RPM / W` e alerta `< 30W` em `CoolerPanelView` + `TurboStatusView`.

## [AL-COOLER-013] Correção do Bug do LED Vermelho no REDMAGIC 5 Pro (`0x1013` RGB vs BGR + Perímetro HSV Saturado)
* **Erro:** Mesmo após `[AL-COOLER-010]`, o LED físico do `RM Magcooler 5pro` continuava aceso em vermelho no modo térmico azul (`< 65°C`), e cores de transição entre `65°C` e `75°C` eram ignoradas pelo firmware.
* **Evidência Real (`~/.cooler.log` + protocolo oficial `cn.nubia.externdevice` V3.4.0):**
  1. A engenharia reversa de `cn.nubia.externdevice` V3.4.0 / `Hitomatito/RedmagicCooler` (testado em hardware real Heat Sink 5 Pro) comprova que `0x1013` (`props = 0x1A`: `.read | .write | .notify`, sem `.writeWithoutResponse`) usa ordem padrão `[effect, R, G, B]` (`0x01` Rainbow, `0x02` Colorful Breath, `0x03` Mono Breath, `0x04` Steady; Off = `[0x04, 0, 0, 0]`).
  2. O commit `25c54f3` (`[AL-COOLER-010]`) inverteu indevidamente as escritas do 5 Pro para BGR, enviando `[04, FF, 64, 00]` (`R=255, G=100, B=0` — vermelho vivo) sempre que o Mac estava `< 65°C`.
  3. Sondagem GATT ao vivo no Build 26 provou que `ATT_READ_REQ` em `0x1013` no firmware do 5 Pro sempre retorna o inicializador estático `04 FF 64 00` mesmo após escritas confirmadas de `[04 00 64 FF]`, de modo que o readback de `0x1013` não ecoa escritas no 5 Pro e a validação de cor requer inspeção visual.
* **Solução Permanente:**
  1. `RedMagicDriver.encodeLightPayload` restaurado para `[effect, R, G, B]` (e `[0x04, 0, 0, 0]` para Off no 5 Pro) com log de propriedades GATT descobertas.
  2. `AutopilotPolicy.heatColor` atualizado na Zona 2 (`blueMaxC..yellowC`) para interpolar ao longo do perímetro HSV (`S=1, V=1`, `216.47° → 51.76°`), garantindo `max == 255, min == 0` em toda a faixa térmica (`35°C..95°C`).
  3. `AppDelegate.scheduleLedReassertion` reforçado com reenvio primário em `0.50s` + follow-up em `1.20s` após trocas de `0x1011`.

## [AL-COOLER-014] Ressurreição de UUID Legado no "Change Device" Bloqueando Varredura BLE de Novos Coolers (Black Shark)
* **Erro:** Ao clicar em `Change Device…` para trocar do REDMAGIC 5 Pro para um Black Shark (Shark Arsenal), o app nunca iniciava a varredura (`BLE — scanning for device selection` ausente no log) e voltava imediatamente a reconectar no REDMAGIC 5 Pro antigo (`BLE — reconnecting to selected peripheral`).
* **Causa-Raiz:**
  1. `CoolerBLEManager.preferredDeviceUUIDString` lia o domínio legado `UserDefaults(suiteName: "com.redmagic.cooler")` sempre que `PreferredDeviceUUID` era removido de `UserDefaults.standard` (`com.smartcooler.mac`), regravando o UUID antigo do REDMAGIC 5 Pro imediatamente após `changeDevice()`.
  2. `startScanning()` não diferenciava reconexão de descoberta explícita (`forceDiscovery`), entrando no atalho `knownPeripheral()` e mudando `phase` para `.connecting` (`isBusy == true`), o que ocultava o `DevicePickerView`.
  3. `didDiscover` descartava anúncios sem nome local antes de checar `DeviceProfile.matching` por Manufacturer Data (`0x8F 0x03`) ou Service UUID (`A0A0`), e ignorava upgrades de `SCAN_RSP`.
* **Solução Permanente:**
  1. Migração única do domínio legado no `init` protegida por `Config.Key.legacyDeviceMigrated`, removendo qualquer leitura de `com.redmagic.cooler` do getter `preferredDeviceUUIDString`.
  2. `resetForRescan()` limpa `PreferredDeviceUUID` + `PreferredDeviceProfileId`, força `forceDiscovery: true` e arma fallback de `1.5s` caso `cancelPeripheralConnection` não entregue callback imediato; `armScanSettleTimer()` registra resumo da varredura no `~/.cooler.log`.
  3. `didDiscover` prioriza `CBAdvertisementDataLocalNameKey`, executa `DeviceProfile.matching` antes do guard de nome vazio e atualiza candidatos se um `SCAN_RSP` posterior elevar o suporte. `DeviceProfile` e `BlackSharkDriver` ampliados para `A0A0` (16/128-bit), `BR52`, `discoverServices(nil)` e `preferredWriteType` adaptativo.

## [AL-COOLER-015] Black Shark 6 Max (BR64 FW `1.1.9`): 40W Reais Exigem `Custom Gear 5` (`04 05`), Não Preset `Overclock` (`01 00`)
* **Erro:** Ao acionar Turbo (100%), Auto Tier 4 (100%) ou Manual Max (95–100%) no Black Shark 6 Max (BR64, FW `1.1.9`), o cooler travava em `25W` (`0x19`, ~5100–5460 RPM) mesmo com `vinTier = 15` (`15V` PD) e `Low-TEC = OFF`, enquanto o slider manual no app oficial Shark Arsenal atingia `40W` (`0x28`, ~5700 RPM). Adicionalmente, um quadro inicial de wake com `vinTier = 0` rebaixava momentaneamente a marcha para Gear 1 (`8W`).
* **Evidência Real (`~/.cooler.log`, readback pós-CCCD de `0x05 0x05 0x08` antes do sync):**
  1. Com o cooler rodando a 40W pelo app oficial Shark Arsenal, a leitura imediata retornou `8B 06 20 00 0E 37 44 16 28 0F 01` (`watts=40W`, `rpm=5700`, `vinTier=15`) e **`86 05 08 00 04 05`** (`WorkMode = 0x04 Custom`, `gear = 0x05`).
  2. Em contraste, `06 05 00 00 01 00` (`Overclock`) e `06 05 00 00 04 04` (`Custom Gear 4`) produziram ambos exatamente `25W` (`0x19`) na mesma fonte/cabo.
* **Solução Permanente:**
  1. `BlackSharkDriver.coolingCommands` no BR64 passa a usar sempre `BR64WorkMode.custom` (`0x04`) com marcha `1..5` limitada por `br64MaxCustomGear(forInputVoltsTier:)` — enviando **`[0x06, 0x05, 0x00, 0x00, 0x04, 0x05]`** para Turbo/Max (40W reais em `vinTier >= 15`), além de ajustar `.medium` (`>= 75%` -> Gear 4, `< 75%` -> Gear 3) para expor todas as 5 marchas.
  2. `br64MaxCustomGear`, `br64AllowsOverclock` e `coolerNote` ignoram `vinTier == 0` transitório de wake; consultas iniciais do BR64 disparam após o CCCD assentar (`0.30s..0.78s`) com `syncHardwareToActiveMode` diferido para `1.00s`.
  3. Controle `Low-TEC (Anti-gelo)` (`0x05 0x06 0x00 0x00 <00|01>`) exposto no painel Cooling exclusivamente para coolers com `supportsLowTec == true`.
  4. *(Build 41)* Adicionado seletor `Modo Turbo (6 Max)` (`TurboPresetPickerView`) exclusivo quando `supportsNativeOverclock == true` e `appMode == .turbo`, mantendo `40W Máx (Gear 5)` (`0x04 0x05`) como padrão (`TurboPreset.maxPower` e em Auto/Manual) e permitindo optar por `Overclock Nativo` (`0x01 0x00`, ~25W regulado pelo MCU em `vinTier >= 12`, com fallback automático para Custom Gear limitado se `< 30W` e proteção `< 36°C` intacta).

## [AL-COOLER-016] Telemetria Térmica no Apple M5: `AppleSMC` Real (`Te*`/`Tp*`/`Tg*`) vs `IOHID` (`PMU tdie`/`PMU2 tdie`)
* **Erro:** Em Apple M5, o painel exibia temperaturas ~8–11°C abaixo de monitores nativos como o Burrow para CPU e ~22°C abaixo para GPU (`52.3°C` no nosso app vs `74–78°C` reais na GPU).
* **Evidência Real (medição simultânea IOHID + `AppleSMC` no Apple M5):**
  1. `IOHID` `PMU tdie1..14` (`67.6°C`) mapeia exatamente `TPD0..TPDC` (PMU1) e `PMU2 tdie1..10` (`52.3°C`) mapeia `TRD0..TRD9` (PMU2) — ambos são chips de energia, não os núcleos do silício.
  2. `AppleSMC` (acessível sem `sudo` via `IOConnectCallStructMethod`, `sizeof(SMCKeyData_t) == 80`, offsets `key=0, dataSize=28, dataType=32, result=40, data8=42, data32=44, bytes=48`) expõe os núcleos reais: `Te*` (4 E-cores: `73.4°C`), `Tp*` (14 P-cores: `80.0°C`), `Tg*` (23 GPU cores: `74.4°C`), `Ts00..Ts0R` (SoC, excluindo palm-rest `Ts0P`/`Ts1P`), `TB0T..TB2T` (bateria) e `TH0T`/`TH0x` (SSD).
  3. Struct Swift nativa para `SMCKeyData_t` pode sofrer padding diferente da ABI C do kernel; usar buffer bruto de `80` bytes com offsets explícitos elimina risco de alinhamento.
* **Solução Permanente:** `ThermalMonitor.swift` lê `AppleSMC` primeiro com cache persistente de descritores `(key, dataSize, dataType)` (filtragem case-sensitive para não misturar `TPD*`/`TRD*`/`TCMb`/`TVD*`/`Ta*` com `Te*`/`Tp*`/`Tg*`), caindo por categoria para `IOHID` somente se alguma categoria não existir no SMC, e invalidando ambos os caches em `invalidateCache()`.

## [AL-COOLER-017] REDMAGIC 5 Pro (`PA3136`, `FV1B.3.6.8` / `V119`): Protocolo Exato Extraído do APK Oficial CN `头玩` (`V3.4.0.202610301050`) e Proteção da Flash PhyPlus de 8 KB
* **Erro:** Escritas rápidas em `0x1013` (`150ms` software Pulse / arraste contínuo / `1 Hz` térmico), fan `0x1012 = 100` (`0x64`), assinatura de `0x1016` (`LOGGER`) e polling 2s em `0x1015` causavam travamento do MCU LED em azul fraco ou instabilidade; além disso, testes isolados desconectando o BLE logo após gravar davam o falso diagnóstico de "travado em Arco-Íris", pois o firmware `V119` reverte visualmente para Arco-Íris ao desconectar o BLE (exceto `06` Off).
* **Evidência Real (descompilação direta de `externDevice-V3.4.0.202610301050_975RELEASE.apk` + validação ao vivo segurando a conexão BLE):**
  1. **Classes oficiais `Jacket5ManagerV2`, `Jacket5ActivityV3`, `C7389h`, `C7288e0`, `C7291f0`, `Jacket3Processor`:**
     - `0x1012` (`FAN_MODE`): faixa estrita **`40..80`** (`f35885L0=40`, `f35886M0=80`; acima de `80` loga `"err fan"` e corrige para `80`).
     - Notificações: assina `0x1015` e `5833ff03`, nunca `0x1016`, zero polling 2s, zero keep-alive, sem `readValue(1013)` pós-escrita.
     - `0x1018` (`ITC`): `Jacket5ManagerV2` força `[0x00]` mesmo em Auto ON.
     - `0x1013` (`C7291f0`): `01 00 00 00` Rainbow, `02 00 00 00` Breath Full, **`03 R G B` Breath Single** (validado ao vivo como respiração verde com `03 84 CC 16`), **`04 R G B` Solid / Always On** (validado ao vivo como **vermelho fixo** mantendo BLE conectado com `04 FF 00 00`), **`06 00 00 00` LED Off** (persiste mesmo desconectado).
     - **Seletor de cor (`C7288e0`):** `ColorSeekBar.onProgressChanged` é vazio — só envia `0x1013` uma vez em `onStopTrackingTouch` (protegendo a flash PhyPlus `OTAF_NVM_ADDR` de 8 KB / GC bloqueante de `226 ms`).
  2. **Por que a varredura rápida anterior (`220ms`) rejeitou `0x04`:** disparar escritas em `0x1013` a cada `220ms` colidiu com a janela de erase/GC (`112–226 ms`) da flash NOR, e os testes isolados posteriores desconectavam logo após escrever (acionando o reset de desconexão para Arco-Íris).
* **Solução Permanente (Builds 37–39):**
  1. `RedMagicDriver.encodeLightPayload` no 5 Pro implementa a tabela oficial completa do `头玩` (`01`, `02`, `03 R G B`, `04 R G B`, `06 00 00 00`); `encodeFanByte`/`decodeFanPercent` mapeia `40..100%` ↔ `40..80`; `0x1016` e polling 2s desativados no 5 Pro.
  2. `HueSpectrumPickerView` passa `isFinal` (`mouseUp` = `true`) e `applyLedHue` adia a escrita BLE na 5 Pro até `mouseUp` (`RedMagicDriver.shouldDeferHueWriteUntilMouseUp`), mantendo arraste ao vivo no Black Shark 6 Max.
  3. Mantidas todas as proteções de flash no 5 Pro: zero streaming de LED por software, deduplicação (`lastWrittenLightPayload`, invalidada só em troca de `0x1011`), debounce `0.65s`, deadband térmico (`>= 2.5s` e `Δ >= 32`) e zero `readValue(1013)` automático pós-escrita.
  4. Em `selectMode(.auto)`, `autopilot.resetStandby(isStandby: true)` só dispara quando nenhum outro cooler já está ativo em `.auto` (Multi-Cooler).








## [AL-COOLER-018] Família REDMAGIC Completa (4 Pro / 5 Pro / 6 Pro / 6 Pro+ / 8 Pro): Alinhamento Byte-a-Byte com APK CN `头玩` (`V3.4.0.202610301050`)
* **Erro:** Antes da Build 40, as correções da 5 Pro não cobriam 4 Pro / 6 Pro / 6 Pro+ / 8 Pro: o driver ainda escrevia `0x01`/`0x08` em `0x1011`, até `100` (`0x64`) em `0x1012`, `[0x00, 0x00, 0x00, 0x00]` para LED Off em `0x1013`, assinava `0x1016` (`LOGGER`, texto ASCII) esperando frames binários `0xAA`, não ligava `0x1017` Overclock nem desativava `0x1018` ITC nos 6 Pro/6 Pro+/8 Pro, e tratava tag `0x04` de `0x1015` (temperatura) como sensor Hall.
* **Evidência Real (descompilação direta de `externDevice-V3.4.0.202610301050_975RELEASE.apk`):**
  1. `Jacket4ActivityV3`, `Jacket5ActivityV3`, `Jacket6ProManagerV2`, `Jacket6ProPlusManagerV2`, `Jacket8ProManagerV2`, `Jacket8ProViewModel`: **todos** usam `0x1011` = `0x02` (ON) / `0x03` (OFF) e `0x1012` teto **`80`** (`40..80` contínuo no 4/5 Pro; 9 marchas `[40, 46, 52, 58, 64, 68, 72, 76, 80]` no 6 Pro / 6 Pro+ / 8 Pro).
  2. `C7291f0` + `C7288e0`: **todos** usam `0x1013` `01/02/03/04/06` (`06 00 00 00` = Off) e commit de cor apenas no `onStopTrackingTouch` (`mouseUp`).
  3. `Jacket6ProProcessor` / `Jacket8ProProcessor` / `C5379b` / `C5448b`: nenhum assina `0x1016` (`LOGGER`). 6 Pro / 6 Pro+ / 8 Pro usam `0x1017` (`0x01`/`0x00`) para Overclock, `0x1018` (`0x00`) para desativar PID interno, `0x1014`/`0x1015` tag `0x04` para temperatura signed `Int8` (com offset **`-6°C`** no 8 Pro), tag `0x05` `onOutputHasLoad` (`bytes[1] & 0x80 != 0`), e no 8 Pro tag `0x08`/`0x1019`/`0x101C` para **RPM Big-Endian** (`(b[0] << 8) | b[1]`) e tag `0x09`/`0x101A`/`0x101D` para **Watts (`0..50W`)**.
  4. `DeviceHelperKt`: adiciona `PA1246`, `红魔散热器6pro`, `红魔散热器6` e `红魔散热器5`.
* **Solução Permanente (Build 40):** `RedMagicDriver`, `CoolerBLEManager` e `DeviceProfile` unificados para toda a família REDMAGIC com cobertura completa em `tests/main.swift`, mantendo Black Shark 6 Max intacto.

## [AL-COOLER-019] Black Shark 6 Max (BR64): Curva 40W+ (`40°/50°/60°/>70°C`) e Proteção Anti-OTP do Dissipador (`hotC >= 56°C` vs Corte de Hardware em `60°C`)
* **Erro:** (1) Na curva Auto padrão (`40°/46°/52°/58°C`), com a leitura real de silício via `AppleSMC` no M5, o 6 Max acionava `40W` (`Gear 5`) cedo demais em `58°C`; (2) Sob fluxo de ar restrito sob o notebook, o lado quente (`telemetry.hotC`) subia até `60°C` e o firmware do BR64 cortava energia/BLE em loop a cada ~1 minuto (comprovado 5/5 vezes no `~/.cooler.log`: `hot=58–59°C` → `BLE disconnected` segundos depois, tanto em 40W quanto em 25W `nativeOverclock`).
* **Solução Permanente (Builds 42–43):**
  1. `StepLadderCurve` separa coolers `< 40W` (`40°/46°/52°/58°C`) de coolers `40W+` (`40°/50°/60°/>70°C`, releases `38°/47°/57°/67°C`), exigindo estritamente `dieC > 70.0°C` para liberar Tier 4 (`40W`) no modo Auto, com instâncias independentes de `AutopilotPolicy` por curva para suportar Multi-Cooler misto.
  2. `HotSideProtector` (por cooler UUID, para coolers com `hotC > 0` como Black Shark e Flydigi) monitora `telemetry.hotC` em tempo real (`didReceive telemetry` + `tick()`) em **todos os modos** (`Auto`, `Manual`, `Turbo` 40W e `Overclock Nativo` 25W): ao atingir `hotC >= 56°C`, reduz 1 degrau imediatamente (`40W → 25W → 18W → 8W`; se já estiver em `nativeOverclock` 25W, cai direto para `18W`), escala após `12s` em `56–57°C` ou `6s` em `>= 58°C`, nunca desliga o fan (mínimo `8W` / 40% para refrigerar o dissipador), exibe banner `.hotSideThrottled` no `CoolerPanelView` e sobe 1 degrau por vez somente após `20s` contínuos em `hotC <= 51°C`.

## [AL-COOLER-020] REDMAGIC 5 Pro: `0x1011` é a Chave do TEC (Confirmado Fisicamente) e `0x1014` é Valor Congelado (32°C) — Não Exibir
* **Erro:** O driver tratava a tag `0x04` da `0x1015` no 5 Pro como "ímã solto" e não lia `0x1011`/`0x1014`; ao passar a exibir `0x1014` como temperatura, o painel mostrava `32°C` fixos e um falso `Hot 0°C`.
* **Evidência Real (APK `头玩` + teste físico guiado no 5 Pro `V119`, 2026-12-11):**
  1. `Jacket3ActivityV3`: `0x1011` (`HALL_W`) tem 3 rádios — `01` = Auto (TEC liga pelo sensor magnético), `02` = Ligado, `03` = Desligado. Escrevendo `03` + fan `0`: readback `0x03`, **ventoinha parou, luzes (anel + azul interno) apagaram e a placa ficou mais quente que o ambiente** → desligamento real confirmado; o azul interno = indicador de TEC/energia.
  2. `0x1014` (`onTemperature`) só alimenta as faixas do modo de luz "Automático" (`light_auto` = `0x1013 01`, bandas `<18` / `18–24` / `>=25°C`), nunca leitura numérica; ficou em **`32°C` (`0x20`)** com TEC gelando, com TEC desligado e placa quente, e no modo de luz Automático (que no `V119` só cicla cores = igual a Rainbow).
  3. Versão antiga do app ignorava `NSRunningApplication.terminate()` (sem `app stopping` no log) → duas instâncias brigando pelos coolers.
* **Solução Permanente (Builds 44–48):** `RedMagicDriver.reportsLiveTemperature` = `false` no 5 Pro (não lê, não faz polling, ignora `0x1014`/tag `0x04`); readback de `0x1011` entrega `.modeWithTelemetry` com `tecActive` e `hasPlateTemperature = false` (painel: `TEC ligado/desligado`); releitura de `0x1011` `0.45s` após cada escrita de modo; 6 Max deriva `tecActive` de `85 07 08 00 <00|01>` + watts (`2W` = parado); `SingleInstance` faz `forceTerminate()` se a instância anterior não sair em `3.5s`; LED "Auto" (`LedEffect.coolerAuto`, raw `5`) envia `01` só em REDMAGIC.
* **Desligamento do Mac / sono / sair (Build 49):** BR64 não tem comando BLE de ventoinha (BlackSharkLib: "fan is not separately settable"); modo mesa `05 07 00 00 01` corta o TEC mas a ventoinha segue ~3200 RPM / 2W e o LED ficava aceso. `powerDownAllCoolers` agora manda TEC off + LED off (`05 01 00 00 03`, 80 ms depois; ACK `85 01 00 00 01` verificado) e trava o `tick` (`isPoweringDown`) até o `didWake`.

## [AL-COOLER-021] BR64 FW `1.1.9` Mapa Completo de Opcodes (Sem Fan-Off BLE; `0x0B = prepareOta`) & Bateria do MacBook na Barra de Menus
* **Evidência Real (desmontagem `Shark Arsenal App.framework` + probe ao vivo no BR64 FW `1.1.9`, 2026-12-13):**
  1. `CoolerBr64BlePeripheral` suporta apenas `0x01` (LED), `0x05` (WorkMode), `0x06` (Low-TEC/Telemetria), `0x07` (DeskMode — texto oficial: *"LED & Fan enabled (TEC disabled)"*), `0x08` (`setDelayedShutdownTime`, múltiplos de `30 min`, `bytes[5..6]` conta segundos decorridos até `1800s`) e **`0x0B` (`prepareOta`: `05 0B 00 00 00` — NUNCA escrever em probes!)**.
  2. Probe ao vivo confirmou `FAIL (0x00)` em `05 02 00 00 FB/00` (`0x02` é só leitura de RPM LE), `05 05 00 00 FB`, `WorkMode=0/5`, `Gear=0` e `TableMode=2/FF`. `0x04` (`04 30`) retorna versão `"1.1.9"`, `0x09` retorna MAC/UID. Modo leve mantido no desligamento do Mac (`05 07 00 00 01` + `05 01 00 00 03`).
  3. **Bateria MacBook na Barra de Menus (Build 50):** `BatteryMonitor` (`IOKit.ps` + `AppleSmartBattery`) lê `%`, estado de carga, tempo restante e potência assinada W sem `sudo` (convertendo `InstantAmperage` `UInt64` complemento de 2 via `Int64(bitPattern:)`). `MenuBarBatteryGlyph` desenha ícone vetorial `22×11.5 pt` com preenchimento proporcional, raio de carga e cores baixa/crítica usando tinta explícita de `effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])` (`isTemplate = false`) para evitar bugs de tintagem de `NSTextAttachment` em `NSStatusBarButton`. Toggle `Bateria na barra` em Settings (padrão ON, oculto em Desktop Macs sem bateria).

## [AL-COOLER-022] Zumbificação de Reconexão BLE Após Sono do Mac / Bluetooth Off→On (`centralManagerDidUpdateState`)
* **Erro:** Após o Mac dormir (ou o Bluetooth ser desligado e religado), o cooler continuava ligado e anunciando (`RSSI -48 dBm`), mas o app nunca mais tentava reconectar — mesmo após ciclos `.poweredOff (4)` → `.poweredOn (5)` e `system did wake`.
* **Causa Raiz:** Quando o primeiro `connectTimeout` ocorria, `session.phase` ficava em `.reconnecting` (onde `isBusy == true` e `allowsConnectAction == false`). Quando o Mac dormia (`central.state == .poweredOff`), `case .poweredOff:` só fazia `isScanning = false` sem resetar `sessions` nem timers; o `DispatchWorkItem` de `scheduleReconnect` disparava durante `.poweredOff` e retornava sem reagendar (`guard central.state == .poweredOn else { return }`). Ao acordar (`.poweredOn`), `startScanning()` caía em `if existing.phase.isBusy { continue }` e pulava a sessão zumbi permanentemente; além disso `macDidWake()` não chamava reconexão BLE.
* **Solução Permanente (`v3.2.1` Build 52):**
  1. `CoolerBLEManager.resetSessionsForAdapterOffline()` limpa todos os timers, drivers e sessões obsoletas em `.poweredOff`/`.resetting`/`.unauthorized`/`.unsupported` para que `.poweredOn` sempre crie handles `CBPeripheral` novos via `retrievePeripherals`.
  2. `CoolerBLEManager.shouldSkipSessionReconnect(phase:hasPendingReconnect:userInitiated:)` nunca pula `.reconnecting` sem timer armado (`hasPendingReconnect == false`) nem ignora retry explícito (`userInitiated == true`).
  3. `ble.resumeAfterWake()` chamado em `macDidWake()`; `onCoolerConnected` protegido com `guard !isPoweringDown` contra DarkWake; `ConnectionPhase.reconnecting.allowsConnectAction = true` (`"Reconnect"`) permitindo retry imediato sem zerar o modo ativo.
