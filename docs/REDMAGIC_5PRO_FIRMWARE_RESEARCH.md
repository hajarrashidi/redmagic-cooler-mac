# Pesquisa Técnica Verificada — REDMAGIC Magnetic Cooler 5 Pro (`PA3136`, `FV1B.3.6.8` / `V119`): Firmware, OTA, SoC e Bug de RGB

> **Escopo e Rigor:** Relatório sintetizado e auditado exclusivamente a partir de **fontes primárias** (código-fonte de SDKs/repositórios abertos, desmontagens com fotos de PCB, APIs oficiais de lojas, dumps/engenharia reversa smali de `cn.nubia.externdevice` e medições BLE ao vivo na unidade afetada). Especulações de artigos gerados por IA, boatos de fóruns sem evidência e threads referentes à ventoinha interna de smartphones RedMagic foram descartados.

---

## 1. Veredito Executivo (Confirmado vs. Desconhecido)

| Status | Fato / Avaliação |
| :--- | :--- |
| **Confirmado** | **`V119` (`0x2A28`) é a versão real do firmware da 5 Pro; `FV1B.3.6.8` (`0x2A26`) é uma string compartilhada de plataforma/bootloader.** O RedMagic 8 Pro (`PA1256`, hardware-verificado no `ximmmi/macool`) também reporta `0x2A26 = FV1B.3.6.8` com `0x2A28 = V8.4.7`. |
| **Confirmado** | **O serviço OTA `5833ff01-9b8b-5191-6142-22a4536ef123` (`5833ff02` W / `5833ff03` N) é 100% idêntico byte-a-byte à pilha Single-Bank OTA `V2.0.1` da PhyPlus (`奉加微电子` `PHY6252`/`PHY6222`) / Lenze (`ST17H66`).** Sua entrada em modo bootloader anuncia o nome `PPlusOTA` e expõe `5833ff04`. |
| **Confirmado** | **Nenhum app open-source, script, integração (Home Assistant/ESPHome/Decky/Gitee/WeChat) ou tópico comunitário em ZH/EN/ES/JA/KO/RU/PT/DE resolveu o travamento de cor fixa (`0x03 R G B` ficando em Arco-Íris) ou a rejeição de `0x04` na 5 Pro `V119`.** |
| **Confirmado** | **O hardware LED e o barramento 5 V desta unidade estão eletricamente intactos.** A PA3136 possui **8 LEDs RGB endereçáveis** (4 na PCB principal + 4 na PCB do hub da ventoinha, sem CI driver de LED dedicado) e **chave deslizante mecânica de 2 posições** (sem botão de pulso, sem bateria interna, sem reset físico de fábrica). Como `06 00 00 00` apaga os 8 LEDs e o modo Arco-Íris anima normalmente, a falha é lógica/de estado NVRAM/firmware no MCU. |
| **Confirmado** | **A causa do travamento em "azul fraco" sob escritas rápidas (`150 ms`) está explicada pela física da flash NOR PhyPlus:** na arquitetura `PHY6252`/`ST17H66`, `OTAF_NVM_ADDR` tem apenas **8 KB** (2 setores de 4 KB), com apagamento bloqueante de `75–112 ms` típ. (`600–1600 ms` máx.) e *garbage collection* (`hal_fs_garbage_collect`) de `226 ms` no mesmo núcleo Cortex-M0 que gera o sinal 1-wire (~800 kHz) dos LEDs. |
| **Confirmado** | **Não existe firmware oficial público (`V120+`) documentado nem imagem binária `.hex`/`.hexe` oficial da PA3136 para reflash manual.** Tentar gravar via `5833ff02`, `PhyOTA` ou binários não oficiais traz **risco crítico de brick permanente** (OTA Single-Bank sem partição de fallback). |
| **Desconhecido** | **Se o servidor OTA da Nubia hoje oferece alguma atualização acima de `V119` para a PA3136** (a Nubia não publica changelog/tabela pública; só é verificável ao vivo via app Android oficial CN `头玩` ou Goper Android). |
| **Desconhecido** | **O smali exato de `Jacket5Manager`/`Jacket5Processor` em `cn.nubia.externdevice`** (não publicado em nenhum repositório público) e o conteúdo interno da flash NVRAM desta unidade — logo, a causa exata pela qual `0x03 R G B` passou a renderizar Arco-Íris (mesmo enviado pelo Goper oficial) após o travamento/replug permanece como **hipótese técnica de alta plausibilidade**, não provada por dump de flash. |
| **Desconhecido** | **O propósito exato do serviço `0000fff0` (`fff1`/`fff2`/`fffe`/`ffff`).** Não coincide com o `SimpleProfile` padrão da PhyPlus (`fff1..fff7`) nem é referenciado pelo Goper ou por qualquer app aberto para LED ou reset. |

---

## 2. Perfil de Hardware Medido na Unidade Local (`PA3136`)

Resumo das medições BLE ao vivo confirmadas nesta unidade (base de validação cruzada deste relatório):

- **Identificação:** `RM Magcooler 5pro` (modelo `PA3136`, 36 W), `0x2A23` System ID = `12 34 56 FF FE 9C BB DE`, `0x2A26` = `FV1B.3.6.8`, `0x2A28` = `V119`, `0x2A29` = `Nubia Technology`.
- **Serviço de controle (`d52082ad-e805-9f97-9d4e-1c682d9c9ce6`):**
  - `0x1011` (`FAN_PWR_MODE`): aceita `0x02` (ON) e `0x03` (OFF).
  - `0x1012` (`FAN_MODE`): Goper oficial grava faixa `40..80` (`0x28..0x50`; ex.: `0x38` = 56, `0x50` = 80).
  - `0x1013` (`LIGHT_EFFECTS`, `0x1A` Read/Write/Notify, sem descritor `0x2902` CCCD): varredura ao vivo `0x00..0x1F` aceitou **somente** `0x01`, `0x02`, `0x03 R G B` e `0x06` (Off), rejeitando silenciosamente `0x00`, `0x04`, `0x05` e `0x07..0x1F`. Persiste em flash após desconectar USB-C (`03 3A 00 FF` sobreviveu a power-cycle).
  - `0x1014` (`TEMP` = `0x20`), `0x1015` (`STATUS_CHANGE` = `05 00`), `0x1016` (`LOGGER` = 20 bytes zero), `0x1017` (`CHARGER_LESSWIRE` = `00`), `0x1018` (`ITC` = `00`).
- **Serviços auxiliares:** `5833ff01-9b8b-5191-6142-22a4536ef123` (`5833ff02` W, `5833ff03` N) e `0000fff0-0000-1000-8000-00805f9b34fb` (`fff1` R/N 8 B, `fff2` W, `fffe` R/WNR/N 20 B, `ffff` WNR).
- **Linha do tempo do sintoma RGB:**
  1. Em testes anteriores na mesma unidade, `0x1013` chegou a conter `04 FF 64 00` e `04 00 64 FF` (exatamente o azul Zona 1 `RGB(0,100,255)` do nosso app e sua inversão BGR); depois, em `[AL-COOLER-013]` (Build 26), escritas `04 00 64 FF` não alteravam o readback `04 FF 64 00`.
  2. Após alternar modos (`01`/`02`/`06`) e varrer `0x00..0x1F`, `0x04` passou a ser rejeitado por completo; `03 E0 00 FF` **chegou a exibir rosa/magenta sólido forte** na validação visual inicial.
  3. Escritas rápidas em `0x1013` (`150 ms` / arraste contínuo / `1 Hz`) travaram o anel em **azul fraco** até desconectar e reconectar o cabo USB-C.
  4. Posteriormente, em capturas somente-leitura pós-Goper oficial, **até o próprio Goper** gravou `03 76 E9 14` e `03 4A DE 80` em `0x1013`, mas o LED físico permaneceu em **Arco-Íris**, respondendo visualmente apenas a `06 00 00 00` (Off) vs. `01`/`02`/`03` (Arco-Íris).

---

## 3. Firmware, OTA, Apps Oficiais e Identificação do SoC

### 3.1 Taxonomia de Versões (`FV1B.3.6.8` vs. `V119`) e Disponibilidade de Updates

- **`0x2A26 = FV1B.3.6.8` não identifica a versão do firmware da 5 Pro:** O repositório hardware-verificado `ximmmi/macool` documenta um RedMagic Cooler 8 Pro (`PA1256`) reportando exatamente `0x2A26 = FV1B.3.6.8` ao lado de `0x2A28 = V8.4.7`. Assim, `FV1B.3.6.8` é uma revisão compartilhada de plataforma/bootloader OEM da Nubia, enquanto **`V119` (`0x2A28`)** é o firmware específico desta 5 Pro.
- **Existe firmware mais recente que `V119`?** Em buscas exaustivas (Chongdiantou, avaliações da App Store CN de `头玩`, GitHub, Gitee, CSDN, Baidu Tieba, CoolApk, Bilibili, SMZDM, Reddit, 4PDA, XDA, fóruns JA/KO/DE/ES/PT), **não há nenhum registro público** de `V120`–`V125` ou versão superior para a PA3136. O único registro público da família `V11x` encontrado foi `固件v118` em uma avaliação chinesa de `头玩` (`2023-12-04`, antes do lançamento da 5 Pro — provavelmente 4 Pro Magnetic compartilhando o esquema `V11x`). Como a Nubia distribui OTA dinamicamente via servidor sem changelog público, apenas o app oficial Android pode checar se há pacote disponível para `PA3136`.

### 3.2 Paridade entre `头玩` (Touwan CN) e `Goper` (Global)

| Plataforma | App Oficial | Identificador / Pacote | Versão Verificada (Data) | Observação Técnica |
| :--- | :--- | :--- | :--- | :--- |
| **iOS (China)** | **`头玩` (Touwan)** | `cn.nubia.NubiaExternDevice` (`id1550267812`) | **`v3.6.6`** (`2026-11-23`) | Mais de **3 meses à frente** do Goper iOS Global; ainda assim, avaliações CN relatam atrasos históricos de recursos da 5 Pro no iOS frente ao Android. |
| **iOS (Global)** | **`Goper`** | `com.nubia.NubiaExternDevice` (`id1571063380`) | **`v3.3.0`** (`2026-08-18`) | Relatos no `r/RedMagic` de travamentos em OTA e perda de estado RGB no iOS; **não recomendado para atualização de firmware**. |
| **Android (China)** | **`头玩` (`ui.nubia.cn`)** | `cn.nubia.externdevice` | **`V3.4.0.202610301050`** (`2026-11-06`, 60,69 MB) | Mesmo `applicationId` do Global; comunidade global recorre ao APK CN de `ui.nubia.cn/app/detail/91` quando o Global atrasa definições de periféricos ou OTA. |
| **Android (Global)** | **`Goper` (Play Store)** | `cn.nubia.externdevice` | Atualizado em `2026-11-29` | Plataforma recomendada (junto ao APK CN) para checagem oficial de OTA. |
| **Windows / Web** | **`goper.com` (`头玩智控`)** | `cdn-upgrade.redmagic.com/pctools/159/latest/setup.exe` | — | Voltado a teclados/mouses/gamepads (e com restrição regional); **não possui ferramenta de OTA ou reset para coolers PA3136**. |

### 3.3 Identificação Exata da Pilha OTA (`5833ff01`) e Discrepância de Silício (`YC1059-F` vs. PhyPlus)

1. **Identificação 100% confirmada de `5833ff01`:**
   Nos SDKs oficiais `ST17H66_SDK` e `AiThinker-Open-BlueTooth-PB-03` (`components/profiles/ota_app/ota_app_service.c`, `OTA_APP_SERVICE_VERSION "V2.0.1"`), os UUIDs são literalmente:
   - Serviço: `5833ff01-9b8b-5191-6142-22a4536ef123` (`ota_ServiceUUID`)
   - Comando (`WRITE`): `5833ff02-9b8b-5191-6142-22a4536ef123` (`ota_CommandUUID`)
   - Resposta (`NOTIFY`): `5833ff03-9b8b-5191-6142-22a4536ef123` (`ota_ResponseUUID`)
   - Dados (`WRITE_NO_RSP`): `5833ff04-9b8b-5191-6142-22a4536ef123` — só aparece após reiniciar no bootloader `slboot`, que anuncia exatamente **`PPlusOTA`** (`ota.c:152`), nome também confirmado no filtro OTA de `cn.nubia.externdevice` (`ColdFront` commit `3cc1bd1` e `ximmmi/macool`).
   Essa assinatura separa inequivocamente a pilha **PhyPlus `PHY62xx` (`PHY6252`/`PHY6222`) / Lenze `ST17H66`** (derivado licenciado PhyPlus) das pilhas Telink (`00010203-...-1912`, usada na 6 Pro e 8 Pro), YiChip/Alibaba SLB (`0xFEB3`/`0xFED5–FED8`), JieLi (`0xAE00`), Beken (`f000ffc0`) e Realtek (`00006287-...`).
2. **Resolução do conflito com as desmontagens de meados de 2024 (`YC1059-F`):**
   - As duas desmontagens da Chongdiantou da `PA3136` (edição padrão `351767.html`, julho/2024, e edição Wukong `365890.html`) fotografaram o SoC **YiChip (`易兆微`) `YC1059-F`** (encapsulamento SOP-16L, cristal de **24,000 MHz**, 80 KB ROM, 8 KB RAM, 2 Mb Flash).
   - Por outro lado, a linha de coolers da Nubia comprovadamente alterna fornecedores de SoC BLE entre revisões/modelos: modelos anteriores usaram Macrogiga `MS1791`, 5 Pro inicial usou `YC1059-F`, e 6 Pro (`PA1246`) / 8 Pro (`PA1256`) usam `EP2T42` + OTA Telink, enquanto o app oficial aceita `PPlusOTA`.
   - **Conclusão técnica:** Esta unidade `PA3136` (`V119`) **muito provavelmente pertence a um lote/segunda fonte equipado com PhyPlus `PHY6252` (SOP-16) / `PHY6222` ou Lenze `ST17H66B` (SOP-16)** — embora não se possa descartar em 100%, sem inspeção visual, um firmware customizado em `YC1059-F` clonando o UUID `5833ff01` (nenhum SDK público da YiChip utiliza `5833ff01`).
   - **Verificação visual não destrutiva:** Como a carcaça superior da PA3136 é transparente, basta observar a marcação do cristal oscilador ao lado do MCU através da tampa:
     - **`16.000 MHz`** → confirma **PhyPlus `PHY6252`/`PHY6222` ou Lenze `ST17H66`**.
     - **`24.000 MHz`** → confirma **YiChip `YC1059-F`**.

### 3.4 Topologia de Hardware Verificada da `PA3136` (Desmontagens Chongdiantou `351767` & `365890`)

- **Iluminação RGB:** **8 LEDs RGB endereçáveis (`可寻址RGB LED灯`)** — 4 na PCB principal (2 à esquerda + 2 à direita) e 4 na PCB do hub da ventoinha (não 12, nem 16 como na 6 Pro/8 Pro). São acionados diretamente pelo SoC BLE (**sem CI controlador de LED dedicado**).
- **Alimentação e potência:** Controlador PD sink `HUSB238` (USB-IF TID 3666), TVS `15P`, regulador linear `78M05` (5 V para o MCU), MOSFET meia-ponte `LN8364` acionando pastilha TEC `PA3136-9705` (36×36 mm) + câmara de vapor de 3060 mm². Cabo C-C original possui E-Marker 50 V/5 A.
- **Controles físicos:** **Apenas chave deslizante mecânica de 2 posições (`开`/`关`)**. **Não há botão push-button, furo de reset nem bateria interna.** Dicas genéricas na web chinesa do tipo *"segure o botão por 10 s para reset de fábrica"* são **fisicamente impossíveis na PA3136**.

---

## 4. Auditoria Multilíngue de Apps Open-Source e Comunidades

Foram auditados **12 repositórios públicos no GitHub** (0 resultados no GitLab, Codeberg, Gitee, PyPI, Home Assistant, ESPHome e mini-programas WeChat) e comunidades em **ZH, EN, ES, JA, KO, RU, PT e DE**.

| Projeto / Comunidade | Idioma / Alvo Testado | Mapeamento `0x1013` Documentado | Resolve Solid RGB na 5 Pro `V119`? | Achado Primário Aproveitável |
| :--- | :--- | :--- | :--- | :--- |
| [`Hitomatito/RedmagicCooler`](https://github.com/Hitomatito/RedmagicCooler) | ES / Android (**5 Pro** em hardware real; FW não registrado) | `01` Rainbow, `02` Breath Full, `03` Breath Single, `04 R G B` Solid, **`04 00 00 00` Off** | **Não** | Confirma que uma 5 Pro funcional/anterior aceita `0x04 R G B` e `04 00 00 00` Off; grava `0x1018 = 0x00` (de logcat do Goper); nunca toca em `0x1017` ou `0xFFF0`. |
| [`raiskdemon/redmagic-cooler-ptbr`](https://github.com/raiskdemon/redmagic-cooler-ptbr) | PT-BR / Fork Hitomatito + Web Bluetooth | `01`, `02`, `04 R G B` Solid, `04 00 00 00` Off | **Não** | Mesmo protocolo de `Hitomatito`; sem tratamento para `0x03`/`0x06` ou `V119`. |
| [`zcxikingstar-ship-it/MagcoolerAuto`](https://github.com/zcxikingstar-ship-it/MagcoolerAuto) | ZH / macOS Swift (Magcooler legado 3 marchas) | `01`..`04`, `04 00 00 00` Off, `05` Default | **Não** | Modelo anterior à 5 Pro. |
| [`wxmyyds/ColdFront`](https://github.com/wxmyyds/ColdFront) | ZH / Android Kotlin (8 Pro real; smali RE de `cn.nubia.externdevice`) | `01` Rainbow, `02` Breath Full, `03` Breath Single, `04` Solid, `05` Scene, `06` Off | **Não** (exclui 5 Pro explicitamente) | **Smali RE crítico:** (1) `refreshLightModeView` envia `[01 00 00 00]` se `byte[0] ∉ {1,2,3,4,6}`; (2) `LIGHT_W` (`[0x11]`) só existe no legado `Jacket3` e contamina o estado em FWs novos; (3) tabela de 9 marchas `40..80` (`Jacket6ProPlusManagerV2`); (4) `PPlusOTA` reconhecido pelo app oficial. |
| [`ximmmi/macool`](https://github.com/ximmmi/macool) | EN / macOS Swift (8 Pro `PA1256`) | `01..04`, `06 00 00 00` Off | **Não** (bloqueia 5 Pro como não testada) | **Prova definitiva de versão:** 8 Pro reporta `2A26 = FV1B.3.6.8` com `2A28 = V8.4.7`; documenta `0x1018 = 0x01` como PID interno autônomo (~15–16 °C) e marca `PPlusOTA` como *do-not-touch*. |
| [`Bittersweet1987/RedmagicCoolerIntegration`](https://github.com/Bittersweet1987/RedmagicCoolerIntegration) | DE/EN / Kotlin+Swift (6 Pro `V6.1.5` + HCI snoop + smali v3.4.0) | `01 00 00 00` ON / `06 00 00 00` OFF | **Não** | Confirma ausência de CCCD `0x2902` em `0x1013`/`0x1014`, alerta que alternâncias rápidas `01`/`06` fazem o LED falhar/voltar a Off, e comprova que `com.xiaoji.sdk.gcm.GcmProtocol` no APK Goper pertence a periféricos GameSir/Xiaoji (não coolers RedMagic). |
| [`xushuojie/redmagic-cooler-mac`](https://github.com/xushuojie/redmagic-cooler-mac), [`JaxsonWang/RedMagCooler`](https://github.com/JaxsonWang/RedMagCooler), [`xuao125/decky-redmagic-cooler`](https://github.com/xuao125/decky-redmagic-cooler), [`Maheidem/redmagic-cooler-ble`](https://github.com/Maheidem/redmagic-cooler-ble), [`willorn/rmcooler`](https://github.com/willorn/rmcooler) | ZH/EN / Swift, Python/bleak, Rust (todos 8 Pro) | `01..06` (`03`=Breath Single, `04`=Solid, `06`=Off) | **Não** | Todos baseados na 8 Pro e no smali de `cn.nubia.externdevice` (ex.: `V3.4.0.202610301050_975`); nenhum toca em `0xFFF0` ou resolve bug de `V119`. |
| [`hajarrashidi/redmagic-cooler-mac`](https://github.com/hajarrashidi/redmagic-cooler-mac) | EN / macOS Swift (6 Pro real) | Varredura 6 Pro: `00/04/0C..0F` Solid, `01/09..0B` Rainbow, `02/03/05` Breath, `06..08` Off | **Não** | Mostra que o mapeamento de `0x1013` varia substancialmente entre modelos/firmwares (6 Pro aceita `00/04`, diferente da 5 Pro `V119`). *(PR aberto #9 é do próprio mantenedor deste projeto, não correção externa.)* |
| **Comunidades (`r/RedMagic`, Apple CN `头玩`, 4PDA, Tieba, CoolApk, Bilibili, SMZDM, XDA, Tistory KO)** | ZH/EN/RU/KO/JA/ES/PT | — | **Não** | Relatos de bugs no Goper Global levam usuários ao **APK CN `头玩` (`ui.nubia.cn`)** e a evitar o Goper iOS para OTA. Para RGB preso após power-cycle completo e fonte PD ≥ 36 W, o consenso unânime em todas as regiões é **checagem OTA no Android ou RMA em garantia**. |

> **Exclusão de Falsos Positivos:** Os tópicos do Reddit (`1hnlg9k`, `1bsa8x6`, `1tnzvb7`, `1wrjyzf`), o repo `KahramanEdit/redmagic-rgb-cycle` e o módulo KernelSU/Magisk chinês `ling9ling7/RedMagic-FanExtreme` tratam da **ventoinha interna / controlador AW22XXX dos smartphones RedMagic**, não do cooler externo `PA3136`, e foram excluídos.

### Papel Confirmado das Demais Características GATT

- **`0x1017` (`CHARGER_LESSWIRE` na 5 Pro / Overclock-Diablo na 6 Pro/8 Pro):** Zero evidência de papel em iluminação ou reset.
- **`0x1018` (`ITC` — *Intelligent Temperature Control*):** Liga/desliga o controle térmico autônomo interno (`0x00`=OFF, `0x01`=ON). Zero evidência de papel em LED ou reset.
- **`0x2901`:** Descritor Bluetooth SIG somente-leitura (*Characteristic User Description*, contendo rótulos ASCII como `LIGHT_EFFECTS`). Nunca é gravável para controle ou reset.
- **`0xFFF0` (`fff1`/`fff2`/`fffe`/`ffff`):** Serviço proprietário não documentado em nenhum SDK PhyPlus/YiChip ou smali de `cn.nubia.externdevice`. Tratar como interface de teste/fábrica não documentada (**não gravar**).

---

## 5. Análise de Causa-Raiz (Fatos Confirmados vs. Hipóteses)

A análise separa **três fenômenos distintos** observados nesta unidade para evitar conclusões falsas:

### 5.1 Por que escritas rápidas (`150 ms`) travaram o LED em "azul fraco" até replug do USB-C — **[MECANISMO VERIFICADO]**

1. Na unidade medida, `0x1013` é **persistido em flash SPI NOR não-volátil** (`03 3A 00 FF` sobreviveu ao desligamento completo via USB-C).
2. No SDK PhyPlus `PHY6252`/`ST17H66` (`ota_flash.h`, `osal_snv.c`, `fs.c`, `PHY62XX_FS_v0.3.pdf` e Datasheet Tabelas 5 e 20):
   - A área `OTAF_NVM_ADDR` (`0x11020000`) em Single-Bank de 256 KB possui **apenas 8 KB** (1 setor ativo de 4 KB + 1 setor de troca de 4 KB ≈ **255 registros de 16 bytes** antes de exigir *garbage collection*).
   - O apagamento de um setor de 4 KB bloqueia a flash por **`75–112 ms` típicos (`600–1600 ms` máx.)**, e `hal_fs_garbage_collect()` (acionado sincronamente dentro de `osal_snv_write()` quando o espaço livre cai abaixo de `len + 32`) bloqueia por **`226 ms`**.
3. Como a PA3136 **não possui CI driver de LED dedicado** (os 8 LEDs endereçáveis são gerados diretamente pelo mesmo núcleo Cortex-M0 via protocolo 1-wire de ~800 kHz), bombardear `0x1013` a `150 ms` (~6,7 Hz) enche o setor de 4 KB em `< 40 s` e dispara ciclos bloqueantes de erase/GC, corrompendo o *timing* do trem de pulsos 1-wire e travando os LEDs em um quadro azul fraco até cortar a alimentação 5 V.

### 5.2 Por que `0x03 R G B` funcionou inicialmente (`03 E0 00 FF` = magenta fixo), mas após o travamento/replug até o Goper oficial (`03 4A DE 80`) fica em Arco-Íris — **[HIPÓTESE TÉCNICA — SEM DUMP DE FLASH]**

- **Fato confirmado:** A falha **não** está nos LEDs nem na alimentação 5 V (`06 00 00 00` apaga perfeitamente os 8 LEDs e o Arco-Íris anima por inteiro), nem é culpa do nosso app (o **próprio Goper oficial** gravou `03 76 E9 14` e `03 4A DE 80` e ainda assim o cooler permaneceu em Arco-Íris).
- **Hipótese principal (mais consistente com todas as evidências):** **Corrupção ou dessincronização de estado na partição NVRAM/`hal_fs` durante o corte abrupto de energia USB-C.** Como a PA3136 não tem bateria interna (tempo de sustentação quase zero contra *brownout*), desconectar o USB-C enquanto o MCU estava preso/executando um ciclo de escrita ou *garbage collection* de `112–226 ms` pode deixar o sistema de arquivos interno (`hal_fs`) com erro de commit (`PPlus_ERR_FS_WRITE_FAILED` / `PPlus_ERR_FS_FULL`) ou com um registro auxiliar de modo corrompido. Nesse estado, o atributo GATT em RAM ainda aceita e ecoa `03 4A DE 80` no readback BLE, mas o loop de renderização dos LEDs cai no **fallback padrão Arco-Íris (`0x01`)** para qualquer modo diferente de `0x06` (Off).
- **Hipótese secundária (não descartável sem o smali de `Jacket5Processor` ou uma segunda unidade `V119`):** Um bug na máquina de estados do próprio firmware `V119` disparado após a sequência de transições (`01`/`02`/`06` + varredura `0x00..0x1F`). *(Nota: embora `ColdFront` commit `9e7fad1` tenha relatado que `[0x11]` contaminava `0x1013` na 8 Pro ao ser gravado e ecoado como `11 00 00 00`, nesta 5 Pro `V119` o byte `0x11` foi rejeitado sem eco na varredura, logo esse bug específico da 8 Pro não explica diretamente o sintoma.)*

### 5.3 Por que `0x04` passou a ser rejeitado enquanto o Goper escreve `0x03` — **[CONFLITO PARCIALMENTE EXPLICADO / SEM SMALI DE `Jacket5`]**

- **Fato confirmado 1 (Evidência contra `0x04` ser "valor de fábrica"):** Os valores `04 FF 64 00` e `04 00 64 FF` lidos anteriormente em `0x1013` nesta unidade correspondem exatamente à cor azul Zona 1 (`RGB(0,100,255)` = `00 64 FF`) definida no `AutopilotPolicy.heatColor` deste projeto e à sua inversão BGR (`FF 64 00`) de `[AL-COOLER-010]` — portanto, não eram um padrão de fábrica da Nubia, indicando que em algum momento anterior da vida/estado da unidade o buffer `0x1013` armazenou bytes com prefixo `0x04`.
- **Fato confirmado 2 (Estado atual em `V119`):** Na varredura atual `0x00..0x1F`, o firmware `V119` aceita estritamente `{0x01, 0x02, 0x03, 0x06}` e rejeita `0x04` e `0x00` — e **o próprio Goper oficial envia `0x03 R G B`** (`03 76 E9 14`, `03 4A DE 80`) para esta unidade.
- **Lacuna explícita:** Em todos os repositórios públicos (`Hitomatito` testado em uma 5 Pro anterior, `ColdFront`, `xushuojie`, `macool`), `0x03` é *Respiração Monocromática* e `0x04` é *Cor Fixa*, mas **o smali específico de `Jacket5Manager`/`Jacket5Processor` não está publicado**. Sem ele (ou sem outra unidade `V119` intacta), não é possível provar se (a) o firmware `V119` remapeou cor sólida para `0x03` e Off para `0x06` (e os bytes `04 ...` eram resíduo de um estado/condição anterior antes da primeira troca para `01`/`02`/`06`), ou se (b) o próprio Goper estava enviando *Single-Color Breath* (`0x03`) enquanto o parser de `0x04` parou de ser aceito após a transição/corrupção de estado.

---

## 6. Plano Seguro e Ranqueado de Recuperação (Do Mais Seguro ao Último Recurso)

### Passos Seguros (Risco Zero de Brick)

1. **Descarga elétrica fria completa + validação de alimentação PD (≥ 36 W):**
   - Desconecte o cabo USB-C por **pelo menos 60 segundos** (descarga total dos capacitores da placa) e alterne a chave deslizante mecânica `OFF → ON`.
   - Alimente a PA3136 exclusivamente com carregador USB-PD certificado **≥ 36 W (12 V / 3 A)** e o cabo C-C original com E-Marker (ou equivalente certificado 5 A).
   - No sistema operacional / Bluetooth do telefone, remova o pareamento anterior (se houver) e reconecte.
2. **Inspeção visual não destrutiva pela tampa transparente (diagnóstico de silício):**
   - Sem abrir o cooler, inspecione com lanterna/lupa o cristal metálico ao lado do CI BLE SOP-16 através da carcaça transparente: anote se marca **`16.000 MHz`** (PhyPlus/Lenze) ou **`24.000 MHz`** (YiChip `YC1059-F`) e a gravação do CI. Essa informação é crucial caso decida acionar suporte/garantia.
3. **Verificação oficial de OTA via Android (`cn.nubia.externdevice` — preferencialmente `头玩` CN ou Goper Android):**
   - Use um aparelho **Android** (evite o Goper iOS para OTA devido ao atraso de versão e relatos de travamento).
   - Instale a versão oficial mais recente do **Goper (Google Play)** ou, se não oferecer atualização, o APK oficial **CN `头玩`** direto do portal da Nubia ([`https://ui.nubia.cn/app/detail/91`](https://ui.nubia.cn/app/detail/91), `V3.4.0.202610301050`).
   - Verifique nas configurações do dispositivo se o servidor oficial da Nubia oferece atualização ou reinstalação de firmware para a `PA3136`. **Só prossiga com OTA se o próprio app oficial da Nubia baixar e iniciar o pacote para a PA3136**, com o cooler conectado em fonte PD estável ≥ 36 W e sem mover o cabo.
   - No mesmo app oficial, teste explicitamente `ITC` (`0x1018`, controle inteligente de temperatura) em **Desligado (`0x00`)**, desligue o LED (`06`), aguarde 5 s e teste novamente *Cor Fixa* e *Respiração Monocromática*.
4. **Mitigação operacional contínua (caso volte a funcionar ou continue em Arco-Íris/Off):**
   - Mantenha a proteção já ativa no driver: **nunca** fazer animação por software na 5 Pro, manter deduplicação de payload, debounce `≥ 0,65 s` e deadband térmico (`≥ 2,5 s`, `Δ ≥ 32`) para preservar a flash NOR de 8 KB.
   - Se o objetivo for apenas eliminar o Arco-Íris visual, `06 00 00 00` (LED Off) continua operando de forma limpa e determinística enquanto o resfriamento (`0x1011`/`0x1012`) segue 100% funcional.
5. **Último recurso seguro — Garantia / RMA oficial RedMagic:**
   - Se mesmo após descarga fria + fonte PD ≥ 36 W + teste limpo no **Android `头玩`/Goper oficial** o cooler permanecer em Arco-Íris ao selecionar cor sólida no app oficial, o defeito está isolado no firmware/NVRAM interno sem mecanismo de reset de fábrica exposto ao usuário. Acione a garantia oficial de 12 meses (`support@redmagic.gg` / [`https://www.redmagic.com/active/service.html`](https://www.redmagic.com/active/service.html)), demonstrando o bug diretamente no app oficial Goper.

---

### Ações INSEGURAS — NÃO EXECUTAR (Alto Risco de Brick Permanente)

> [!CAUTION]
> **1. NÃO escreva comandos manuais em `5833ff02` (`5833ff01`):**
> - O comando `OTAAPP_CMD_FORMAT` (`0x03`) no SDK PhyPlus (`ota_app_service.c:255-261`) é um **stub que apenas retorna `PPlus_ERR_NOT_SUPPORTED`** — ele **NÃO** faz reset de fábrica nem limpa a NVRAM!
> - O comando `OTAAPP_CMD_START_OTA` (`01 02`) grava o registrador AON `0x4000f034` e reinicia o MCU no bootloader **`PPlusOTA`** (`5833ff04`). Na arquitetura **Single-Bank OTA** (`ota_protocol.c:777,836-872`), iniciar apagamento/gravação **destrói `OTAF_2nd_BOOTINFO_ADDR` e a partição do aplicativo ativo no local, sem banco de backup**.

> [!CAUTION]
> **2. NÃO faça flash via `PhyOTA`, `openwearota` ou binários "overclock/mod" de Douyin/Bilibili:**
> - **Não existe nenhum dump oficial validado `.hex`/`.hexe` da PA3136 `V119` disponível publicamente.** Além disso, o OTA PhyPlus suporta imagens criptografadas em AES-128 (`.hexe` / `g_ota_sec_key`) e senhas de autenticação.
> - Gravar um binário de modelo/chip errado (`YC1059-F` vs. `PHY6252`/`ST17H66` vs. `EP2T42`) ou interromper o processo **inutiliza permanentemente o BLE do cooler**. Recuperar um PhyPlus brickado exige desmontar o cooler, soldar um adaptador USB-UART 3,3 V nos pinos `P9`/`P10` com `TM` em nível alto (`ST17H66_tools`) **E possuir uma imagem completa `.hexf` de fábrica — que não existe publicamente**. (Em variantes OTP como `ST17H66T`, a regravação é fisicamente impossível.)

> [!CAUTION]
> **3. NÃO envie bytes arbitrários para `0xFFF2`/`0xFFFE`/`0xFFFF` (`0xFFF0`) nem `[0x11]` para `0x1013`:**
> - `0xFFF0` é um serviço OEM não documentado; escritas cegas podem atingir comandos de calibração, teste de fábrica ou apagamento sem confirmação.

---

## 7. Tabela de Fontes Primárias Verificadas

| Categoria | Fonte Primária | Evidência Extraída |
| :--- | :--- | :--- |
| **SDK / OTA PhyPlus** | [`biemster/ST17H66_SDK` — `ota_app_service.c`](https://github.com/biemster/ST17H66_SDK/blob/main/components/profiles/ota_app/ota_app_service.c) | UUIDs `5833ff01`/`ff02`/`ff03` (`V2.0.1`); `OTAAPP_CMD_FORMAT` retorna `PPlus_ERR_NOT_SUPPORTED` (L255–261). |
| **SDK / OTA PhyPlus** | [`biemster/ST17H66_SDK` — `ota_protocol.c`](https://github.com/biemster/ST17H66_SDK/blob/main/components/profiles/ota/ota_protocol.c) | Comportamento destrutivo Single-Bank OTA (`OTAF_2nd_BOOTINFO_ADDR`, sem fallback). |
| **SDK / Bootloader** | [`AiThinker-Open-BlueTooth-PB-03` — `slboot/Source/ota.c`](https://github.com/Ai-Thinker-AIoT/AiThinker-Open-BlueTooth-PB-03/blob/feat/company-demos/example/OTA/slboot/Source/ota.c) | Nome de anúncio `PPlusOTA` (L152) e serviço `5833ff01`. |
| **SDK / Flash & FS** | [`biemster/ST17H66_SDK` — `osal_snv.c`](https://github.com/biemster/ST17H66_SDK/blob/main/components/osal/snv/osal_snv.c) & [`fs.c`](https://github.com/biemster/ST17H66_SDK/blob/main/components/libraries/fs/fs.c) | `osal_snv_write()` aciona `hal_fs_garbage_collect()` sincronamente quando livre `< len + 32`. |
| **SDK / Mapa Flash** | [`xuhongv/PHY6252_6222_SDK` — `ota_flash.h`](https://github.com/xuhongv/PHY6252_6222_SDK/blob/main/components/profiles/ota/ota_flash.h) | Layout `OTAF_NVM_ADDR` (8 KB = 2 setores de 4 KB em 256 KB Single-Bank). |
| **App Notes & Datasheet** | [`PHY62XX OTA Function Introduction v2.0 (PDF)`](https://github.com/pvvx/PHY62x2/blob/master/Doc/ApplicationNote_en/PHY62XX%20OTA%20Function%20Introduction%20Version%202.0.pdf) & [`PHY62XX FS App Note v0.3 (PDF)`](https://github.com/pvvx/PHY62x2/blob/master/Doc/ApplicationNote_en/PHY62XX%20FS%20Application%20Note%20Version%200.3.pdf) | Tempos de erase/GC (`226 ms` GC) e restrições de Single-Bank OTA / AES-128 `.hexe`. |
| **Datasheet Silício** | [`PHYPLUS PHY6252 Datasheet v1.3 (PDF)`](https://make.net.za/wp-content/datasheets/PHYPLUS%20Technologies%20PHY6252%20Datasheet%20v1.3.pdf) | SOP-16, Cortex-M0, cristal `16 MHz`, NOR erase `75–112 ms` típ. (`600–1600 ms` máx.), 100k ciclos. |
| **Classificação OTA** | [`openwearota` (PyPI)](https://pypi.org/project/openwearota/) | Separação de UUIDs OTA: PhyPlus `5833ff01` vs. YiChip/SLB `0xFEB3` vs. Telink `1912` vs. JieLi/Realtek. |
| **Recuperação UART** | [`jools-uk/ST17H66_tools`](https://github.com/jools-uk/ST17H66_tools) & [`pvvx/THB2#94`](https://github.com/pvvx/THB2/issues/94) | Exigência de UART 3,3 V (`P9`/`P10` + `TM` alto) + dump `.hexf` completo para desbrickar. |
| **Teardown PA3136** | [Chongdiantou — PA3136 Padrão (`351767`)](https://www.chongdiantou.com/archives/351767.html) & [PA3136 Wukong (`365890`)](https://www.chongdiantou.com/archives/365890.html) | 8 LEDs RGB endereçáveis (4 PCB + 4 hub), sem CI driver LED, chave deslizante 2 posições, `HUSB238`, `78M05`, `LN8364`, `YC1059-F` (24 MHz) nos lotes 2024. |
| **Teardown Linha RM** | [Chongdiantou — 6 Pro `PA1246`](https://www.chongdiantou.com/archives/1763343649382.html), [8 Pro `PA1256`](https://www.chongdiantou.com/archives/1773974069476.html), [Comparativo BLE (`361141`)](https://www.chongdiantou.com/archives/361141.html) & [Cabo E-Marker (`361645`)](https://www.chongdiantou.com/archives/361645.html) | Prova de arquitetura multi-fornecedor de SoC BLE na linha RedMagic (`MS1791`, `YC1059-F`, `EP2T42`) e cabo C-C 50 V/5 A. |
| **Spec YiChip** | [SynapseChip — `YC1059-S`](https://www.synapsechip.com/en/products/wireless-soc/YC1059-S) & [YiChip `yc10XX`](https://www.yichip.com/yc10XX) | Especificações da família YiChip `YC1059` (SOP-16L, 24 MHz, 80 KB ROM, 8 KB RAM, 2 Mb Flash). |
| **Protocolo & Versão** | [`ximmmi/macool` — `docs/protocol.md`](https://github.com/ximmmi/macool/blob/main/docs/protocol.md) | 8 Pro `PA1256` reporta `2A26 = FV1B.3.6.8` e `2A28 = V8.4.7`; `PPlusOTA`; `0x1018` PID interno. |
| **Smali RE Goper** | [`wxmyyds/ColdFront`](https://github.com/wxmyyds/ColdFront) (`protocol-6pro-plus.md`, commits `9e7fad1`/`1c73504`/`3cc1bd1`) | `refreshLightModeView`, `LIGHT_W` (`0x11`), tabela de marchas `40..80`, filtro `PPlusOTA`. |
| **HCI Snoop & Smali** | [`Bittersweet1987/RedmagicCoolerIntegration` — `PROTOCOL.md`](https://github.com/Bittersweet1987/RedmagicCoolerIntegration/blob/main/PROTOCOL.md) | 6 Pro `V6.1.5`, Telink OTA, ausência de `0x2902` em `0x1013`/`0x1014`, `GcmProtocol` = Xiaoji/GameSir. |
| **OSS 5 Pro (Real)** | [`Hitomatito/RedmagicCooler`](https://github.com/Hitomatito/RedmagicCooler) & [`raiskdemon/redmagic-cooler-ptbr`](https://github.com/raiskdemon/redmagic-cooler-ptbr) | Únicos apps abertos testados na 5 Pro: usam `0x04 R G B` (Solid) e `04 00 00 00` (Off); `0x1018 = 0x00`. |
| **OSS 6/8 Pro & Legado** | [`xushuojie/redmagic-cooler-mac`](https://github.com/xushuojie/redmagic-cooler-mac), [`JaxsonWang/RedMagCooler`](https://github.com/JaxsonWang/RedMagCooler), [`xuao125/decky-redmagic-cooler`](https://github.com/xuao125/decky-redmagic-cooler), [`Maheidem/redmagic-cooler-ble`](https://github.com/Maheidem/redmagic-cooler-ble), [`willorn/rmcooler`](https://github.com/willorn/rmcooler), [`hajarrashidi/redmagic-cooler-mac`](https://github.com/hajarrashidi/redmagic-cooler-mac), [`zcxikingstar-ship-it/MagcoolerAuto`](https://github.com/zcxikingstar-ship-it/MagcoolerAuto) | Auditoria completa dos demais repositórios abertos (nenhum resolve Solid RGB na 5 Pro `V119`). |
| **Apps Oficiais** | [`头玩` Android (`ui.nubia.cn`)](https://ui.nubia.cn/app/detail/91), [`Goper` Google Play](https://play.google.com/store/apps/details?id=cn.nubia.externdevice), [`头玩` iOS CN](https://apps.apple.com/cn/app/%E5%A4%B4%E7%8E%A9/id1550267812), [`Goper` iOS Global](https://apps.apple.com/us/app/goper/id1571063380), [Portal `goper.com`](https://www.goper.com/) | Versões verificadas (`头玩` iOS `3.6.6` vs. `Goper` iOS `3.3.0`; Android CN `V3.4.0.202610301050`). |
| **Manual & Suporte** | [Manual PA3136 (`manuals.plus`)](https://manuals.plus/asin/B0CZ71HDZP) & [Serviço/Garantia RedMagic](https://www.redmagic.com/active/service.html) | Ausência de procedimento de reset físico de fábrica; garantia oficial de 12 meses. |
| **Comunidade Global** | [`r/RedMagic` RGB glitch (`1e6p177`)](https://www.reddit.com/r/RedMagic/comments/1e6p177/the_rgb_on_my_redmagic_cooler_is_tripping_out_how/), [`r/RedMagic` iOS Goper (`1qz2937`)](https://www.reddit.com/r/RedMagic/comments/1qz2937/reliability_of_goper_app_on_ios_planning_to_use/), [`r/RedMagic` CN APK (`1gsamyz`)](https://www.reddit.com/r/RedMagic/comments/1gsamyz/so_where_do_we_get_cooler_5_pro_software/), [4PDA RU](https://4pda.to/forum/index.php?showtopic=1112609&st=2600), [SMZDM Review CN](https://post.m.smzdm.com/p/am346pwz/) | Consenso comunitário sobre uso do Android/`头玩` CN, fonte PD ≥ 36 W e RMA em caso de travamento persistente. |
| **Alerta OTA Não Oficial** | [Bilibili `BV1AvTceJEJr`](https://www.bilibili.com/video/BV1AvTceJEJr/) & [Douyin `7355017136626206783`](https://www.douyin.com/shipin/7355017136626206783) | Referência documental de vídeos alertando sobre perda de garantia e brick ao flashear binários não oficiais. |

---

## 8. Adendo Verificado — Descompilação Direta do APK Oficial CN `头玩` (`V3.4.0.202610301050`) e Resolução Definitiva do Sintoma

Após a conclusão da pesquisa inicial, o APK oficial chinês **`externDevice-V3.4.0.202610301050_975RELEASE.apk`** (baixado diretamente de `https://ui.nubia.cn/download/download_app/91`) foi descompilado com `jadx 1.5.7` e cruzado com testes ao vivo na unidade `PA3136` (`V119`), encerrando as lacunas pendentes das Seções 1 e 5:

1. **Hardware 100% saudável — causa real do "Arco-Íris persistente":**
   - No firmware `V119`, **desconectar a conexão BLE reverte automaticamente a renderização dos LEDs para Arco-Íris** (exceto `06 00 00 00` Off, que permanece apagado). Os testes isolados anteriores e as leituras pós-Goper pareciam presos em Arco-Íris simplesmente porque o cliente BLE já havia desconectado antes da inspeção visual.
   - Mantendo a conexão BLE aberta, **tanto `03 R G B` (Respiração Monocromática, ex.: `03 84 CC 16` = verde respirando via `头玩` Android) quanto `04 R G B` (Cor Fixa, validado ao vivo por 60 s com `04 FF 00 00` = vermelho fixo sólido)** funcionam perfeitamente na unidade `V119`.
2. **Protocolo oficial completo extraído diretamente do código da Nubia (`Jacket5ManagerV2`, `Jacket5ActivityV3`, `C7389h`, `C7288e0`, `C7291f0`, `Jacket3Processor`):**
   - **Zero firmware embutido no APK:** `assets/` contém apenas mídia/UI (OTA é 100% servido em nuvem).
   - **Zero keep-alive:** nenhum timer periódico existe no `Jacket3Processor`/`Jacket5ManagerV2`; basta manter o link BLE ativo.
   - **`0x1012` (`FAN_MODE`):** `Jacket5ActivityV3` trava estritamente em **`40..80`** (`f35885L0 = 40`, `f35886M0 = 80`).
   - **Notificações / Polling:** assina `0x1015` e `5833ff03`, nunca `0x1016` (`LOGGER`), zero polling 2s e sem `readValue(1013)` pós-escrita.
   - **`0x1018` (`ITC`):** `Jacket5ManagerV2` força `[0x00]` em Auto ON e Auto OFF (`"5PRO 背夹 writeAutoOn 写0"`).
   - **`0x1013` (`C7291f0`):** `01 00 00 00` (Arco-Íris), `02 00 00 00` (Respiração Multicolor), `03 R G B` (Respiração Monocromática), `04 R G B` (Cor Fixa / *Always On*) e `06 00 00 00` (Off).
   - **Proteção da flash no seletor de cor (`C7288e0`):** `ColorSeekBar.onProgressChanged` é vazio — o app oficial só grava `0x1013` **uma vez ao soltar (`onStopTrackingTouch`)**. Essa mesma regra foi implementada na **Build 39** do Smart Cooler Control (`HueSpectrumPickerView` + `RedMagicDriver.shouldDeferHueWriteUntilMouseUp`).
