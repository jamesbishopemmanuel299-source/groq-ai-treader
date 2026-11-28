// CREOVOX AI MT5 DEMO EA
// Demo-only bridge: sends MT5 BTCUSD indicators to CREOVOX backend,
// receives AI trade plans, and places demo orders with strict risk controls.
#property strict
#property version "1.0"
#include <Trade/Trade.mqh>
CTrade trade;

input string ApiBaseUrl = "https://YOUR-RENDER-SERVICE.onrender.com";
input string AllowedSymbol = "BTCUSD";
input double RiskPercent = 0.25;          // risk per trade, percent of equity
input double MaxDailyLossPercent = 1.0;   // stop for the day after this loss
input int MaxOpenPositions = 1;
input int PollSeconds = 60;
input ulong MagicNumber = 28112026;
input int DeviationPoints = 30;

datetime lastBar = 0;
int dayOfYear = -1;
double dayStartEquity = 0;
bool dailyStop = false;

string JsonNumber(string body, string key)
{
   string token = "\"" + key + "\":";
   int p = StringFind(body, token);
   if(p < 0) return "";
   p += StringLen(token);
   while(p < StringLen(body) && (StringGetCharacter(body,p)==' ')) p++;
   int e = p;
   while(e < StringLen(body))
   {
      ushort c = StringGetCharacter(body,e);
      if((c>='0' && c<='9') || c=='-' || c=='.' || c=='e' || c=='E' || c=='+') e++;
      else break;
   }
   return StringSubstr(body,p,e-p);
}
string JsonString(string body, string key)
{
   string token = "\"" + key + "\":\"";
   int p = StringFind(body, token);
   if(p < 0) return "";
   p += StringLen(token);
   int e = StringFind(body, "\"", p);
   if(e < 0) return "";
   return StringSubstr(body,p,e-p);
}
double ReadNum(string body, string key)
{
   string v=JsonNumber(body,key);
   if(v=="") return 0.0;
   return StringToDouble(v);
}
bool IsDemoAccount()
{
   return (AccountInfoInteger(ACCOUNT_TRADE_MODE)==ACCOUNT_TRADE_MODE_DEMO);
}
void UpdateDailyGuard()
{
   MqlDateTime dt; TimeToStruct(TimeCurrent(),dt);
   if(dayOfYear != dt.day_of_year)
   {
      dayOfYear=dt.day_of_year;
      dayStartEquity=AccountInfoDouble(ACCOUNT_EQUITY);
      dailyStop=false;
   }
   if(dayStartEquity>0)
   {
      double lossPct=(dayStartEquity-AccountInfoDouble(ACCOUNT_EQUITY))/dayStartEquity*100.0;
      if(lossPct>=MaxDailyLossPercent) dailyStop=true;
   }
}
int CountMyPositions()
{
   int count=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket>0 && PositionGetString(POSITION_SYMBOL)==_Symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC)==MagicNumber) count++;
   }
   return count;
}
double CalculateLots(double entry,double sl)
{
   double riskMoney=AccountInfoDouble(ACCOUNT_EQUITY)*RiskPercent/100.0;
   double tickSize=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE);
   double tickValue=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_VALUE);
   double distance=MathAbs(entry-sl);
   if(tickSize<=0 || tickValue<=0 || distance<=0) return 0;
   double lossPerLot=(distance/tickSize)*tickValue;
   if(lossPerLot<=0) return 0;
   double lots=riskMoney/lossPerLot;
   double step=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
   double minLot=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);
   double maxLot=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX);
   if(step<=0) return 0;
   lots=MathFloor(lots/step)*step;
   lots=MathMin(lots,maxLot);
   if(lots<minLot) return 0; // never round up beyond configured risk
   return NormalizeDouble(lots,2);
}
bool GetSnapshot(string &payload)
{
   double close1=iClose(_Symbol,PERIOD_H1,1);
   double ema9=iMA(_Symbol,PERIOD_H1,9,0,MODE_EMA,PRICE_CLOSE);
   double ema21=iMA(_Symbol,PERIOD_H1,21,0,MODE_EMA,PRICE_CLOSE);
   int hFast=iMA(_Symbol,PERIOD_H1,9,0,MODE_EMA,PRICE_CLOSE);
   int hSlow=iMA(_Symbol,PERIOD_H1,21,0,MODE_EMA,PRICE_CLOSE);
   int hRsi=iRSI(_Symbol,PERIOD_H1,14,PRICE_CLOSE);
   int hAtr=iATR(_Symbol,PERIOD_H1,14);
   if(hFast==INVALID_HANDLE || hSlow==INVALID_HANDLE || hRsi==INVALID_HANDLE || hAtr==INVALID_HANDLE) return false;
   double a[],b[],r[],t[];
   ArraySetAsSeries(a,true); ArraySetAsSeries(b,true); ArraySetAsSeries(r,true); ArraySetAsSeries(t,true);
   bool ok=CopyBuffer(hFast,0,1,1,a)==1 && CopyBuffer(hSlow,0,1,1,b)==1 &&
           CopyBuffer(hRsi,0,1,1,r)==1 && CopyBuffer(hAtr,0,1,1,t)==1;
   IndicatorRelease(hFast); IndicatorRelease(hSlow); IndicatorRelease(hRsi); IndicatorRelease(hAtr);
   if(!ok || close1<=0 || t[0]<=0) return false;
   string trend=(a[0]>b[0] ? "BULLISH" : (a[0]<b[0] ? "BEARISH" : "NEUTRAL"));
   payload=StringFormat("{\"symbol\":\"%s\",\"timeframe\":\"H1\",\"price\":%.8f,\"ema9\":%.8f,\"ema21\":%.8f,\"rsi14\":%.4f,\"atr14\":%.8f,\"trend\":\"%s\",\"change_24h_pct\":0}",
                        _Symbol,close1,a[0],b[0],r[0],t[0],trend);
   return true;
}
void RequestAndTrade()
{
   if(!IsDemoAccount()) { Print("Safety stop: this EA only operates on MT5 DEMO accounts."); return; }
   if(_Symbol!=AllowedSymbol) { Print("Attach EA to ",AllowedSymbol," only. Current: ",_Symbol); return; }
   UpdateDailyGuard();
   if(dailyStop) { Print("Daily loss limit reached. Trading paused until next server day."); return; }
   if(CountMyPositions()>=MaxOpenPositions) return;

   string payload;
   if(!GetSnapshot(payload)) { Print("Waiting for MT5 indicator data."); return; }
   char data[],result[];
   StringToCharArray(payload,data,0,WHOLE_ARRAY,CP_UTF8);
   string headers="Content-Type: application/json\r\n";
   string responseHeaders;
   ResetLastError();
   int status=WebRequest("POST",ApiBaseUrl+"/api/mt5/analyze",headers,15000,data,result,responseHeaders);
   if(status!=200) { Print("CREOVOX API request failed. HTTP=",status," error=",GetLastError()); return; }
   string body=CharArrayToString(result,0,-1,CP_UTF8);
   string action=JsonString(body,"action");
   double entry=ReadNum(body,"entry");
   double sl=ReadNum(body,"stop_loss");
   double tp=ReadNum(body,"take_profit_1");
   if(action!="BUY" && action!="SELL") { Print("AI says WAIT or no valid setup."); return; }
   if(entry<=0 || sl<=0 || tp<=0) { Print("Rejected invalid AI levels."); return; }
   double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   double current=(action=="BUY"?ask:bid);
   if(action=="BUY" && !(sl<current && tp>current)) return;
   if(action=="SELL" && !(sl>current && tp<current)) return;
   double lots=CalculateLots(current,sl);
   if(lots<=0) { Print("Rejected: calculated volume below broker minimum at selected risk."); return; }
   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(DeviationPoints);
   bool sent=false;
   if(action=="BUY") sent=trade.Buy(lots,_Symbol,0,sl,tp,"CREOVOX AI demo");
   else sent=trade.Sell(lots,_Symbol,0,sl,tp,"CREOVOX AI demo");
   if(!sent) Print("Order rejected: ",trade.ResultRetcode()," ",trade.ResultRetcodeDescription());
   else Print("Demo order sent: ",action," lots=",lots," SL=",sl," TP1=",tp);
}
int OnInit()
{
   if(!IsDemoAccount()) { Print("Initialization blocked: demo account required."); return INIT_FAILED; }
   if(_Symbol!=AllowedSymbol) { Print("Attach to ",AllowedSymbol," chart."); return INIT_FAILED; }
   EventSetTimer(MathMax(15,PollSeconds));
   UpdateDailyGuard();
   Print("CREOVOX AI MT5 Demo EA started. No live-account trading is permitted.");
   return INIT_SUCCEEDED;
}
void OnDeinit(const int reason) { EventKillTimer(); }
void OnTimer() { RequestAndTrade(); }
void OnTick() {}
