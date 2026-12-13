#

# <p align="center"> Configuração BC250 + CachyOS (Bootloader Limine) + PS5 </p>

#

**Script testado na versão Desktop do CachyOS com Bootloader Limine.**

**Esse tutorial apenas reúne informações dispersas em diferentes GitHubs. Deixarei os devidos créditos, ao final, à fonte e/ou criador de cada uma das etapas reunidas aqui.**

#

## <p align="center"> 1. CachyOS </p>

#

Baixe o CachyOS em [https://cachyos.org/download/](https://cachyos.org/download/) e durante a instalação escolha o **Bootloader Limine**.

#
#

## <p align="center"> 2. Scripts de Instalação e Otimizaçõe </p>

#

Os comandos abaixo executam os scripts na ordem recomendada. O script 01 instala o kernel personalizado do MastaG diretamente dos GitHub Releases, sem depender do repositório quebrado. O script 02 prepara os repositórios, dependências e ferramentas de teste. O script 03 aplica as otimizações, instala o governor, configura swap, parâmetros do kernel, telemetria, KytyPS5-Native e desbloqueio das CUs.

```console 01
curl -s https://raw.githubusercontent.com/LnhoJ/BC250-CachyOS-PS5/refs/heads/main/01-kernel_mastag.sh | sudo bash
```

> Após este script, recomenda-se reiniciar para bootar no kernel instalado antes de prosseguir.

```console 02
curl -s https://raw.githubusercontent.com/LnhoJ/BC250-CachyOS-PS5/refs/heads/main/02-pre_config.sh | sudo bash
```

> Após este script, recomenda-se reiniciar caso queira usar o FurMark durante o teste de estabilidade das Compute Units (CUs). Caso contrário, pode-se reiniciar após o script 03.

```console 03
curl -s https://raw.githubusercontent.com/LnhoJ/BC250-CachyOS-PS5/refs/heads/main/03-config.sh -o /tmp/03-config.sh
chmod +x /tmp/03-config.sh
sudo /tmp/03-config.sh
```

> O script 03 pergunta se deseja tornar o desbloqueio das 40 CUs permanente e se deseja habilitar o governor no boot. Teste antes de confirmar, pois, caso ocorra alguma instabilidade a ponto de ser necessário desligar a BC250, você não terá uma configuração instável persistente ao religar a máquina.

> Em caso de desligamento forçado, todas as otimizações feitas permanecem, apenas o desbloqueio das 40 CUs é revertido para o padrão, caso não tenha sido tornado permanente.

> Reinicie para todas as otimizações entrarem em funcionamento.

#

**Caso haja instabilidades:** Será necessário desbloqueio individual de cada CU para saber qual está instável.

Primeiro use o comando:

```console
curl -L -o bc250-cu-live-manager.sh https://raw.githubusercontent.com/WinnieLV/bc250-cu-live-manager/refs/heads/main/bc250-cu-live-manager.sh
chmod +x bc250-cu-live-manager.sh
sudo ./bc250-cu-live-manager.sh
```

Para ativar individualmente: use `e` para editar a tabela das CUs ativas, `h` `j` `k` `l` para mover, `barra de espaço` para ativar ou desativar, `a` ou `enter` para aplicar, em seguida escreva `accept` para aceitar e `y` para aplicar as mudanças.

Após verificar indivualmente cada CU e deixar a instável desativada, use `w` para registrar as alterações e `i` para instalar o serviço e tornar permanente.


#

## <p align="center"> 3. CPU </p>

#

Caso queira ajustar a CPU, teste frequência e tensão com:

<pre>
bc250-detect --frequency X --vid Y
</pre>

- `X` = frequência em MHz (cuidado com valores maiores que 3800)

- `Y` = tensão em mV (cuidado com valores maiores que 1200)

Exemplo:

```console
bc250-detect --frequency 3500 --vid 1050
```

Para manter o valor testado com a finalidade de validar fora do Konsole, adicione `-k`:

```console
bc250-detect --frequency 3500 --vid 1050 -k
```

**Teste básico de estabilidade:**

Abra duas janelas no Konsole.

- Uma com:

```console
watch -n 1 "cat /proc/cpuinfo | grep MHz"
```

- Outra com:

```console
stress --cpu 16 --timeout 60
```

Verifique se todos os núcleos mantêm o clock desejado sem instabilidades.

Para tornar permanente:

```console
bc250-apply --install overclock.conf
sudo systemctl enable --now bc250-smu-oc
```

#

## <p align="center"> 4. GPU </p>

#


Para modificar os valores, edite os seguintes parâmetros no arquivo de configuração `config.toml` na pasta `/etc/cyan-skillfish-governor-smu/`(é possivel copiar e colar o diretório ao lado na barra do gerenciador de arquivos):

<pre>
[frequency-range]
min = 350    # MHz
max = 1500   # MHz
</pre>

<pre>
[[safe-points]]
frequency = 350
voltage = 700

[[safe-points]]
frequency = 700
voltage = 725

[[safe-points]]
frequency = 1000
voltage = 750

[[safe-points]]
frequency = 1250
voltage = 775

[[safe-points]]
frequency = 1500
voltage = 800

[[safe-points]]
frequency = 1700
voltage = 840

[[safe-points]]
frequency = 1900
voltage = 900

[[safe-points]]
frequency = 2100
voltage = 980
</pre>

**Atenção:**
- Frequências acima de **2000 MHz** podem ser perigosas.

- Ajuste os `safe-points` com valores testados para sua placa, pois os valores em `voltage` são apenas exemplos. O silício de cada placa pode exigir ajustes.

- Nunca ultrapasse **1000 mV** em `voltage` (a menos que saiba o que está fazendo).

- Faça **undervolt** gradual: reduza 25 mV de cada vez e, se houver instabilidade, aumente 25 mV. Se quiser um ajuste ainda mais fino, 10 mV.

Salve o arquivo e teste os novos parâmetros com:

```console
sudo systemctl start cyan-skillfish-governor-smu
```

Se alterar algum parâmetro em `config.toml` posteriormente, reinicie o serviço:

```console
sudo systemctl restart cyan-skillfish-governor-smu
```

Para tornar o governor permanente entre reinicializações:

```console
sudo systemctl enable cyan-skillfish-governor-smu
```

> Antes de tornar permanente, execute um teste de estresse (ex.: **Superposition** em 1080p Extreme).

> Para confirmar se a tensão correta foi aplicada, verifique o campo `Tensão principal` na aba `Gráficos` do **CPU-X**.

#

## <p align="center"> Agradecimentos e Créditos </p>

#

- [rw-r-r-0644/bc250-core-unlock](https://github.com/rw-r-r-0644/bc250-core-unlock)

- [Forbidden-Darkness/AMD-BC-250-UEFI-v2.2-Firmware-Menu-Script](https://github.com/Forbidden-Darkness/AMD-BC-250-UEFI-v2.2-Firmware-Menu-Script/)

- [MastaG/linux-cachyos-bc250](https://github.com/MastaG/linux-cachyos-bc250)

- [WinnieLV/bc250-cu-live-manager](https://github.com/WinnieLV/bc250-cu-live-manager)

- [filippor/cyan-skillfish-governor](https://github.com/filippor/cyan-skillfish-governor)

- [bc250-collective/bc250_smu_oc](https://github.com/bc250-collective/bc250_smu_oc/)

- [ElektricM/amd-bc250-docs](https://elektricm.github.io/amd-bc250-docs/)

- [Snk-B/BC250-Cockpit-Pro](https://github.com/Snk-B/BC250-Cockpit-Pro)

- [MastaG/KytyPS5-Native](https://github.com/MastaG/KytyPS5-Native)

#
#
