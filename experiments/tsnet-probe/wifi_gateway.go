package main

import (
	"context"
	"errors"
	"slices"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/tailcfg"
)

// Serialize using a remote exit node with changing our own advertisements.
// The backend also rejects simultaneous use of the two exit modes.
func (runtime *h2tRuntime) selectExitNode(ctx context.Context, client *local.Client, id tailcfg.StableNodeID) error {
	runtime.gatewayMu.Lock()
	defer runtime.gatewayMu.Unlock()
	if runtime.ctx.Err() != nil {
		return errors.New("Туннель отключён")
	}
	if gateway := runtime.gateway.Load(); id != "" && gateway != nil && gateway.exit {
		return errors.New("Сначала выключите раздачу интернета через это устройство")
	}
	prefs, err := client.EditPrefs(ctx, &ipn.MaskedPrefs{
		Prefs: ipn.Prefs{ExitNodeID: id}, ExitNodeIDSet: true, ExitNodeIPSet: true, AutoExitNodeSet: true,
	})
	if err != nil {
		return err
	}
	if prefs == nil || prefs.ExitNodeID != id || prefs.AutoExitNode != "" || prefs.ExitNodeIP.IsValid() {
		return errors.New("Tailscale не подтвердил выбор узла выхода")
	}
	if id != "" {
		runtime.sites.table.Store(nil)
	}
	return nil
}

func (runtime *h2tRuntime) setWiFiGateway(ctx context.Context, client *local.Client, gateway *wifiGateway) error {
	runtime.gatewayMu.Lock()
	defer runtime.gatewayMu.Unlock()
	ticket := &wifiGateway{}
	runtime.gateway.Store(ticket)
	return runtime.commitGateway(ctx, client, gateway, ticket)
}

func (runtime *h2tRuntime) commitGateway(ctx context.Context, client *local.Client, gateway, ticket *wifiGateway) error {
	if runtime.ctx.Err() != nil {
		return errors.New("Туннель отключён")
	}

	// Suspend forwarding while the matching routes are being applied. A network
	// change can also suspend this operation while LocalAPI is responding.
	if runtime.gateway.Load() != ticket {
		return errors.New("Сеть изменилась, маршруты будут проверены повторно")
	}
	operation, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(runtime.ctx, cancel)
	defer stop()

	prefs, err := client.GetPrefs(operation)
	if err != nil {
		return err
	}
	if prefs == nil || runtime.gateway.Load() != ticket {
		return errors.New("Не удалось подтвердить текущие настройки сети")
	}
	if gateway.exit && (prefs.ExitNodeID != "" || prefs.ExitNodeIP.IsValid() || prefs.AutoExitNode != "") {
		return errors.New("Для раздачи интернета выберите прямое подключение без другого Exit Node")
	}
	routes := gateway.routes()
	if !slices.Equal(routes, prefs.AdvertiseRoutes) || prefs.RouteAll != gateway.accept {
		prefs, err = client.EditPrefs(operation, &ipn.MaskedPrefs{
			Prefs:              ipn.Prefs{AdvertiseRoutes: routes, RouteAll: gateway.accept},
			AdvertiseRoutesSet: true,
			RouteAllSet:        true,
		})
		if err != nil {
			return err
		}
		if prefs == nil || !slices.Equal(routes, prefs.AdvertiseRoutes) || prefs.RouteAll != gateway.accept {
			return errors.New("Tailscale не подтвердил объявленные маршруты")
		}
	}
	if err := operation.Err(); err != nil {
		return err
	}
	if !runtime.gateway.CompareAndSwap(ticket, gateway) {
		return errors.New("Сеть изменилась, маршруты будут проверены повторно")
	}
	return nil
}
